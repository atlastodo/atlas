// Atlas Todo's definition (todo-core's definition.json), as client-core's testApp.testutil.ts:
// the app the field policy vectors are written against.

import 'package:atlas_client/policy.dart';

const todoApp = AppDefinition('todo', {
  'project': KindDefinition(self: true),
  'task': KindDefinition(links: [ScopeLink('project_id')]),
  'section': KindDefinition(links: [ScopeLink('project_id')]),
  'label': KindDefinition(),
  'comment': KindDefinition(links: [ScopeLink('task_id', 'task')], actorField: 'author_id'),
  'preference': KindDefinition(),
  'saved_filter': KindDefinition(),
  'reminder': KindDefinition(),
  'activity': KindDefinition(links: [ScopeLink('task_id', 'task'), ScopeLink('project_id')], actorField: 'actor_id'),
  'focus_session': KindDefinition(),
  'habit': KindDefinition(),
  'habit_checkin': KindDefinition(),
  'attachment': KindDefinition(links: [ScopeLink('task_id', 'task')]),
});
