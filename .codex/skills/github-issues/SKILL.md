---
name: github-issues
description: |
  Use Symphony's `github_issue_api` client tool for GitHub Issues workpads,
  comments, and workflow-state transitions.
---

# GitHub Issues

Use this skill for GitHub Issues work during Symphony app-server sessions.

## Primary tool

Use the `github_issue_api` client tool exposed by Symphony's app-server session.
It reuses Symphony's configured GitHub auth for the current repository tracker.

Tool input shape:

```json
{
  "operation": "get_issue | list_comments | create_comment | update_comment | update_issue",
  "issue_number": 123,
  "comment_id": 456,
  "body": "optional markdown body",
  "state": "open | closed",
  "labels": ["optional", "full", "label", "list"]
}
```

## Common workflows

### Fetch the active issue

```json
{
  "operation": "get_issue",
  "issue_number": 123
}
```

### List existing comments

```json
{
  "operation": "list_comments",
  "issue_number": 123
}
```

### Create the `## Codex Workpad` comment

```json
{
  "operation": "create_comment",
  "issue_number": 123,
  "body": "## Codex Workpad\n\n- [ ] Reproduce issue\n- [ ] Implement fix\n- [ ] Validate"
}
```

### Update the existing workpad comment in place

```json
{
  "operation": "update_comment",
  "comment_id": 456,
  "body": "## Codex Workpad\n\n- [x] Reproduce issue\n- [x] Implement fix\n- [ ] Validate"
}
```

### Transition workflow state via labels and issue state

When Symphony is configured with `tracker.state_labels`, use `update_issue` with the
full desired label set and the matching GitHub issue state:

```json
{
  "operation": "update_issue",
  "issue_number": 123,
  "state": "open",
  "labels": ["backend", "status:in-progress"]
}
```

For terminal states:

```json
{
  "operation": "update_issue",
  "issue_number": 123,
  "state": "closed",
  "labels": ["backend", "status:done"]
}
```

## Guidance

- Keep exactly one persistent `## Codex Workpad` comment per issue.
- Prefer editing the existing workpad comment instead of creating new status comments.
- Treat `labels` on `update_issue` as the full desired label list for the issue.
- Keep requests repo-scoped; Symphony already binds the tool to the configured tracker repo.
