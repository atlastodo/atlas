//! The realtime socket: `POST /sync/ws-ticket` issues a single-use ticket, and `GET /sync/ws`
//! redeems it for a live stream of pull-shaped messages.

use std::time::{Duration, Instant};

use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Query, State};
use axum::response::{IntoResponse, Response};
use axum::Json;
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;
use uuid::Uuid;

use super::hub::{SocketHandle, Subscription, TicketScope, WS_TICKET_TTL};
use super::pull::{ops_page, MAX_PULL_LIMIT};
use super::{PullResponse, SyncError};
use crate::apps::{RequestedApps, SessionApps};
use crate::auth::AuthUser;
use crate::error::{AppError, AppResult};
use crate::state::AppState;

/// The socket handshake's query. Not `Debug`: the ticket must never reach a log.
#[derive(Deserialize)]
pub struct WsParams {
    /// The ticket from `POST /sync/ws-ticket` (browsers cannot set WebSocket headers).
    #[serde(default)]
    pub ticket: String,
    #[serde(default)]
    pub since: i64,
}

#[derive(Serialize)]
pub struct WsTicketResponse {
    pub ticket: String,
    pub expires_in: u64,
}

/// `POST /sync/ws-ticket`: a single-use ticket to open the realtime socket, valid for
/// [`WS_TICKET_TTL`]. An access token in the socket URL would sit in proxy logs. The ticket is
/// bound to the caller's user and device, the socket closes when the access token expires, and
/// each connect costs this request from the caller's read budget.
///
/// The socket's app scope is the ticket request's ([`RequestedApps`]), checked here so a refused
/// scope answers this request rather than failing the upgrade.
pub(super) async fn ws_ticket(
    State(state): State<AppState>,
    user: AuthUser,
    requested: RequestedApps,
) -> AppResult<Json<WsTicketResponse>> {
    SessionApps::for_request(&state, &user, requested.clone()).await?;
    let scope = TicketScope {
        requested: requested.0,
        token_apps: user.token_apps.clone(),
        api_token: user.api_token,
    };
    let ticket = state
        .hub
        .issue_scoped_ticket(
            user.user_id,
            user.device_id,
            user.token_expires_at,
            scope,
            Instant::now(),
        )
        .ok_or(AppError::TooManyRequests)?;
    Ok(Json(WsTicketResponse {
        ticket,
        expires_in: WS_TICKET_TTL.as_secs(),
    }))
}

pub mod close_code {
    /// The live stream overflowed this socket's buffer: reconnect; the backfill covers the gap.
    pub const LAGGED: u16 = 1013;
    pub const BACKFILL_FAILED: u16 = 1011;
    /// The access token expired: refresh it, then reconnect with a new ticket.
    pub const TOKEN_EXPIRED: u16 = 4401;
    /// The session was ended server-side; reconnecting is refused until the device signs in again.
    pub const SESSION_REVOKED: u16 = 4403;
    /// Retention purged ops above the cursor during backfill: bootstrap from the snapshot.
    pub const CURSOR_EXPIRED: u16 = 4410;
}

/// Refuse a socket for an account or session the HTTP API would refuse (missing, disabled,
/// deletion-scheduled, or a revoked/expired device or API-token session), so a closed socket
/// cannot reconnect on its still-unexpired access token.
async fn check_ws_session(
    pool: &sqlx::PgPool,
    user: Uuid,
    device: Option<Uuid>,
    api_token: bool,
) -> AppResult<()> {
    let row: Option<(bool, bool, bool, bool)> = sqlx::query_as(
        "SELECT u.disabled_at IS NOT NULL,
                u.deletion_scheduled_at IS NOT NULL,
                CASE WHEN $3 THEN
                    t.id IS NOT NULL AND (t.expires_at IS NULL OR t.expires_at > now())
                ELSE
                    $2::uuid IS NULL OR EXISTS (
                        SELECT 1 FROM refresh_tokens
                         WHERE user_id = $1 AND device_id = $2
                           AND revoked_at IS NULL AND expires_at > now())
                END,
                COALESCE(t.expires_at <= now(), false)
           FROM users u
           LEFT JOIN api_tokens t
             ON $3 AND t.id = $2 AND t.user_id = u.id AND t.revoked_at IS NULL
          WHERE u.id = $1",
    )
    .bind(user)
    .bind(device)
    .bind(api_token)
    .fetch_optional(pool)
    .await?;
    match row {
        None => Err(AppError::Unauthorized),
        Some((true, _, _, _)) => Err(AppError::AccountDisabled),
        Some((_, true, _, _)) => Err(AppError::Forbidden("account scheduled for deletion".into())),
        Some((_, _, _, true)) if api_token => Err(AppError::ApiTokenExpired),
        Some((false, false, false, _)) => Err(AppError::Unauthorized),
        Some((false, false, true, _)) => Ok(()),
    }
}

struct WsSession {
    user: Uuid,
    expires_at: tokio::time::Instant,
    subscription: Subscription,
    handle: SocketHandle,
}

/// `GET /sync/ws?ticket=<ticket>&since=<cursor>`: authenticated live op stream.
///
/// Redeems a ticket from [`ws_ticket`] (401 if unknown, used or expired), checks the account
/// and session, and reads the first backfill page before upgrading, so a cursor below the purge
/// watermark answers `410 cursor_expired` rather than opening a socket that skipped ops. The
/// socket then receives backfill pages and live ops as [`PullResponse`]s, and closes when its
/// token expires or its session ends (see [`close_code`]).
pub(super) async fn ws_handler(
    State(state): State<AppState>,
    Query(params): Query<WsParams>,
    ws: WebSocketUpgrade,
) -> Response {
    let Some(ticket) = state.hub.redeem_ticket(&params.ticket, Instant::now()) else {
        return AppError::Unauthorized.into_response();
    };
    let now = time::OffsetDateTime::now_utc().unix_timestamp();
    if ticket.token_expires_at <= now {
        return AppError::Unauthorized.into_response();
    }
    let user = ticket.user;
    // Registered before the session check, so a session ended in between still closes it.
    let handle = state.hub.register_socket(user, ticket.device);
    if let Err(e) = check_ws_session(&state.pool, user, ticket.device, ticket.scope.api_token).await
    {
        return e.into_response();
    }
    // Subscribe before the backfill read so nothing committed in between is missed.
    let subscription = Subscription::new(&state.hub, user);
    let scope = ticket.scope;
    let apps = match SessionApps::resolve(
        &state,
        user,
        scope.token_apps.as_deref(),
        scope.requested,
    )
    .await
    {
        Ok(apps) => apps,
        Err(e) => return e.into_response(),
    };
    let first = match ops_page(&state.pool, &apps, user, params.since, MAX_PULL_LIMIT).await {
        Ok(page) => page,
        Err(e) => return e.into_response(),
    };
    let now = time::OffsetDateTime::now_utc().unix_timestamp();
    if ticket.token_expires_at <= now {
        return AppError::Unauthorized.into_response();
    }
    let lifetime = Duration::from_secs((ticket.token_expires_at - now) as u64);
    let session = WsSession {
        user,
        expires_at: tokio::time::Instant::now() + lifetime,
        subscription,
        handle,
    };
    ws.on_upgrade(move |socket| handle_socket(socket, state, session, apps, first))
}

fn close_message(code: u16, reason: &'static str) -> Message {
    Message::Close(Some(CloseFrame {
        code,
        reason: reason.into(),
    }))
}

fn payload_message(page: &PullResponse) -> Option<Message> {
    serde_json::to_string(page)
        .ok()
        .map(|s| Message::Text(s.into()))
}

/// A live payload narrowed to the session's apps. Its `from` and `cursor` stay, so a client whose
/// apps had nothing in it still moves its cursor past the other apps' ops without a gap.
fn live_message(apps: &SessionApps, payload: &PullResponse) -> Option<Message> {
    if payload
        .operations
        .iter()
        .all(|op| apps.allows_kind(op.entity.as_str()))
    {
        return payload_message(payload);
    }
    payload_message(&PullResponse {
        operations: payload
            .operations
            .iter()
            .filter(|op| apps.allows_kind(op.entity.as_str()))
            .cloned()
            .collect(),
        cursor: payload.cursor,
        from: payload.from,
    })
}

async fn handle_socket(
    socket: WebSocket,
    state: AppState,
    session: WsSession,
    apps: SessionApps,
    first: PullResponse,
) {
    let WsSession {
        user,
        expires_at,
        mut subscription,
        handle,
    } = session;
    let (mut sender, mut receiver) = socket.split();

    // Backfill until drained; a full page means there may be more. Live messages queue meanwhile.
    let mut page = first;
    loop {
        let full = page.operations.len() as i64 >= MAX_PULL_LIMIT;
        let cursor = page.cursor;
        if let Some(msg) = payload_message(&page) {
            if sender.send(msg).await.is_err() {
                return;
            }
        }
        if !full {
            break;
        }
        page = match ops_page(&state.pool, &apps, user, cursor, MAX_PULL_LIMIT).await {
            Ok(next) if next.operations.is_empty() && next.cursor <= cursor => break,
            Ok(next) => next,
            Err(e) => {
                let close = match e {
                    SyncError::CursorExpired => {
                        close_message(close_code::CURSOR_EXPIRED, "cursor_expired")
                    }
                    _ => close_message(close_code::BACKFILL_FAILED, "backfill_failed"),
                };
                let _ = sender.send(close).await;
                return;
            }
        };
    }

    let ping_every = state.hub.ping_interval;
    let mut ping = tokio::time::interval_at(tokio::time::Instant::now() + ping_every, ping_every);
    ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let expiry = tokio::time::sleep_until(expires_at);
    tokio::pin!(expiry);

    let close = loop {
        tokio::select! {
            incoming = receiver.next() => {
                match incoming {
                    Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break None,
                    Some(Ok(_)) => {}
                }
            }
            broadcast = subscription.recv() => {
                match broadcast {
                    Ok(payload) => {
                        let Some(msg) = live_message(&apps, &payload) else { continue };
                        if sender.send(msg).await.is_err() {
                            break None;
                        }
                    }
                    // A dropped message leaves a gap: close so the reconnect backfill covers it.
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        break Some(close_message(close_code::LAGGED, "lagged"));
                    }
                    Err(broadcast::error::RecvError::Closed) => break None,
                }
            }
            _ = handle.close.notified() => {
                break Some(close_message(close_code::SESSION_REVOKED, "session_revoked"));
            }
            _ = &mut expiry => {
                break Some(close_message(close_code::TOKEN_EXPIRED, "token_expired"));
            }
            _ = ping.tick() => {
                if sender.send(Message::Ping(Default::default())).await.is_err() {
                    break None;
                }
            }
        }
    };
    if let Some(close) = close {
        let _ = sender.send(close).await;
    }
}
