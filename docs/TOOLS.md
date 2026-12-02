# What Claude can do

Jira MCP gives Claude a set of **tools**. Claude picks the right one from what you ask, so you never need to name a tool yourself. This page is a reference for what's possible.

Which tools Claude sees depends on your access setting in the menu bar:

- 📖 **Read**: always available.
- ✏️ **Write**: only in **Read & write** mode.
- 🗑️ **Delete**: only in **Read & write** mode *with* **Allow deleting** turned on.

## Reading

| Tool | | What it does |
|---|---|---|
| `jira_whoami` | 📖 | Shows which Jira site and account are connected, and the current access mode. |
| `jira_search_issues` | 📖 | Searches with JQL, e.g. `project = ABC AND status != Done`. Returns compact summaries, paged. |
| `jira_get_issue` | 📖 | Full detail for one issue: description, people, dates, sub-tasks, links, attachments, latest comments, every non-empty custom field (with its name), and optionally the change history. |
| `jira_get_comments` | 📖 | Comments on an issue (latest first by default, pageable). |
| `jira_get_transitions` | 📖 | Which status changes are possible right now, and any fields they require. |
| `jira_list_projects` | 📖 | Projects you can see, optionally filtered. |
| `jira_get_project` | 📖 | A project's lead, issue types, components and versions. |
| `jira_search_users` | 📖 | Finds people by name or email (optionally only those assignable in a project). |
| `jira_get_create_metadata` | 📖 | The issue types of a project, and the required/optional fields and allowed values for creating one. |
| `jira_list_fields` | 📖 | All fields with their ids, e.g. that "Story Points" is `customfield_10016`. |
| `jira_list_link_types` | 📖 | Link types such as *blocks / is blocked by*. |
| `jira_list_boards` | 📖 | Scrum and Kanban boards. |
| `jira_list_sprints` | 📖 | Active, future or closed sprints on a board. |
| `jira_get_sprint_issues` | 📖 | Issues in a sprint. |

## Changing things

| Tool | | What it does |
|---|---|---|
| `jira_create_issue` | ✏️ | Creates an issue or sub-task. It can set the assignee, priority, labels, components, parent, due date and any custom field. |
| `jira_update_issue` | ✏️ | Edits the summary, description, priority, labels (replace, add or remove), components, due date or any other field. |
| `jira_add_comment` | ✏️ | Adds a comment. |
| `jira_edit_comment` | ✏️ | Changes the text of a comment. |
| `jira_transition_issue` | ✏️ | Changes status (by transition name, id, or target status), optionally with a comment and resolution. |
| `jira_assign_issue` | ✏️ | Assigns to someone ("me", a name, an email…) or unassigns. |
| `jira_link_issues` | ✏️ | Links two issues, e.g. "ABC-1 blocks ABC-2". |
| `jira_add_worklog` | ✏️ | Logs time spent. |
| `jira_move_issues_to_sprint` | ✏️ | Moves issues into a sprint or back to the backlog. |
| `jira_delete_comment` | 🗑️ | Permanently deletes a comment. |
| `jira_delete_issue` | 🗑️ | Permanently deletes an issue. |

## Anything else: `jira_api_request`

For everything the tools above don't cover (watchers, versions, components, filters, dashboards, permissions, workflows, and so on), Claude can call any Jira REST API endpoint directly. Anything your token is allowed to do is reachable this way.

Your access setting still applies to these calls:

| Mode | Allowed requests |
|---|---|
| Read-only | `GET`, plus a short list of `POST` endpoints that only *query* data (search, JQL parsing, bulk fetch, Jira expressions) |
| Read & write | `GET`, `POST`, `PUT` |
| + Allow deleting | also `DELETE` |

Requests can only go to your configured Jira site, and only to paths under `/rest/`.

> **Note:** In Read & write mode, `jira_api_request` can call *any* write endpoint, including bulk operations and project settings, as far as your Jira permissions allow. The **Allow deleting** switch blocks HTTP `DELETE` requests, but a few Jira endpoints delete things through `POST` (for example, bulk operations). If that worries you, stay in Read-only mode and switch to Read & write only when you need it.

## Formatting

- **Jira Cloud** stores rich text in Atlassian Document Format. Jira MCP converts it to Markdown-style text for Claude. When Claude writes descriptions or comments, Markdown (headings, lists, **bold**, `code`, code blocks, links) is converted back to Jira formatting.
- **Server/Data Center** uses Jira wiki markup, which is passed through unchanged.

## Limits and notes

- Uploading attachments isn't supported. Claude can list them but not upload new ones.
- On Jira Cloud, searches need at least one condition. A bare `ORDER BY` query is automatically limited to issues updated in the last year, and Claude is told that this happened.
- Results are trimmed to the useful fields to keep conversations focused. `jira_get_issue` has a `raw` option when the full Jira JSON is needed.
- Very large results are cut off at 100,000 characters, with a note asking for a narrower query.
