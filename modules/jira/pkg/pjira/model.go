// Package pjira is a generic, tenant-agnostic Atlassian Jira client + model.
// It MUST NOT import any pg-pr package, hard-code any tenant string, or run
// any OS-specific command (see the package guardrails test).
package pjira

// AuthState is the result of an auth-status check.
type AuthState string

const (
	AuthOK              AuthState = "OK"
	AuthMissing         AuthState = "MISSING"
	AuthUnauthenticated AuthState = "UNAUTHENTICATED"
	AuthForbidden       AuthState = "FORBIDDEN"
	AuthError           AuthState = "ERROR"
)

// User is a normalized Atlassian user (reporter, assignee, comment/changelog author).
type User struct {
	Email       string `json:"email,omitempty"`
	AccountID   string `json:"account_id,omitempty"`
	DisplayName string `json:"display_name,omitempty"`
}

// ChangelogEntry is one status transition extracted from a Jira changelog.
// ID is the Jira changelog-history id (stable per history entry); it lets
// consumers build collision-free per-event identifiers without re-deriving one
// from the timestamp.
type ChangelogEntry struct {
	ID     string `json:"id"`
	Field  string `json:"field"`
	From   string `json:"from"`
	To     string `json:"to"`
	Author User   `json:"author"`
	At     string `json:"at"` // RFC3339
}

// Comment is one issue comment with its body flattened from ADF to plain text.
// ID is the Jira comment id (stable per comment), carried so consumers can build
// collision-free per-event identifiers.
type Comment struct {
	ID      string `json:"id"`
	Author  User   `json:"author"`
	Body    string `json:"body"`
	Created string `json:"created"` // RFC3339
}

// Issue is the unified normalized issue returned by GetIssue and Search.
type Issue struct {
	Key     string `json:"key"`
	Summary string `json:"summary"`
	Status  string `json:"status"`
	// StatusCategory is Jira's status category key: new, indeterminate or done.
	// Empty (omitted) when Jira reports the legacy "undefined" category or none.
	StatusCategory string `json:"status_category,omitempty"`
	// Parent is the parent issue key (for a child of an Epic, or a sub-task's
	// parent). Empty (omitted) when the issue has no parent.
	Parent    string           `json:"parent,omitempty"`
	IssueType string           `json:"issuetype"`
	Labels    []string         `json:"labels"`
	URL       string           `json:"url"`
	Priority  string           `json:"priority,omitempty"`
	Project   string           `json:"project,omitempty"`
	Created   string           `json:"created,omitempty"`
	Updated   string           `json:"updated,omitempty"`
	Duedate   *string          `json:"duedate,omitempty"`
	Reporter  *User            `json:"reporter,omitempty"`
	Assignee  *User            `json:"assignee,omitempty"`
	Changelog []ChangelogEntry `json:"changelog,omitempty"`
	Comments  []Comment        `json:"comments,omitempty"`
	// Links are the issue's links to other issues, one typed edge each, with
	// Jira's own link type names (no mapping). Omitted when there are none.
	Links []IssueLink `json:"links,omitempty"`
}

// Link directions. They name which side of the link the OTHER issue (IssueLink.Key)
// is on: DirectionOutward means the other issue is the link's outward issue (this
// issue reads "<Outward wording> <Key>", e.g. "blocks ENG-2"); DirectionInward
// means it is the inward issue (this issue reads "<Inward wording> <Key>", e.g.
// "is blocked by ENG-1").
const (
	DirectionInward  = "inward"
	DirectionOutward = "outward"
)

// IssueLink is one typed edge from an issue to another, read from Jira's
// issuelinks field. Type is the raw Jira link type name (for example "Blocks"
// or "Relates"); pjira never maps it onto any other vocabulary.
type IssueLink struct {
	// ID is the Jira link id; DeleteLink takes it.
	ID string `json:"id"`
	// Type is the raw Jira link type name.
	Type string `json:"type"`
	// Direction is DirectionInward or DirectionOutward (see the constants).
	Direction string `json:"direction"`
	// Key is the other issue's key.
	Key string `json:"key"`
	// Inward and Outward are the link type's own wording for each side.
	Inward  string `json:"inward"`
	Outward string `json:"outward"`
}

// CreateLinkRequest is the input to Client.CreateLink: the link type name, the
// direction of Other relative to Key (see DirectionOutward), and both issue keys.
type CreateLinkRequest struct {
	Key       string
	Type      string
	Direction string
	Other     string
}

// LinkResult is the result of Client.CreateLink: the edge that was requested.
// Jira's POST /issueLink answers 201 with no body, so there is no link id; read
// the issue to get one.
type LinkResult struct {
	Key       string `json:"key"`
	Type      string `json:"type"`
	Direction string `json:"direction"`
	Other     string `json:"other"`
}

// LinkType is one issue link type the Jira instance declares: its id, its name
// (the raw TYPE that link-create, create --link and IssueLink.Type use), and its
// own wording for each side.
type LinkType struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Inward  string `json:"inward"`
	Outward string `json:"outward"`
}

// LinkTypesResult is the result of Client.LinkTypes: every link type the
// instance declares, sorted by name.
type LinkTypesResult struct {
	Items []LinkType `json:"items"`
}

// DeleteLinkResult is the result of Client.DeleteLink.
type DeleteLinkResult struct {
	ID      string `json:"id"`
	Deleted bool   `json:"deleted"`
}

// SearchResult is the search envelope: mapped items, an authoritative truncation
// flag, and the token to fetch the next page (empty when last/complete).
type SearchResult struct {
	Items         []Issue `json:"items"`
	Truncated     bool    `json:"truncated"`
	NextPageToken string  `json:"next_page_token,omitempty"`
}

// CreateIssueRequest is the input to Client.CreateIssue: the fields required
// to create a Jira issue (project key, issue type name, summary) plus an
// optional plain-text description, encoded to ADF on the wire (EncodeADFText).
type CreateIssueRequest struct {
	Project     string
	IssueType   string
	Summary     string
	Description string
	// Links are created after the issue exists, one POST /issueLink each, with
	// the new issue as Key. A failure stops at that link and is reported with the
	// new issue's key (the issue itself is already created and is not rolled back).
	Links []LinkSpec
}

// LinkSpec is one create-time link: Type, and the Other issue on Direction's side.
type LinkSpec struct {
	Type      string
	Direction string
	Other     string
}

// CreateIssueResult is the result of Client.CreateIssue: the new issue's key
// and its browse URL (derived the same way Issue.URL is).
type CreateIssueResult struct {
	Key string `json:"key"`
	URL string `json:"url"`
	// Links are the create-time links that were created, in request order.
	Links []LinkResult `json:"links,omitempty"`
}

// TransitionResult is the result of Client.Transition: the issue key and the
// applied target state name. Jira's own transitions POST returns 204 No
// Content, so there is no response body to reflect back — this just confirms
// what was requested succeeded.
type TransitionResult struct {
	Key string `json:"key"`
	To  string `json:"to"`
}

// AddCommentResult is the result of Client.AddComment: the issue key and the
// new comment's Jira id (from the comment POST's response body).
type AddCommentResult struct {
	Key string `json:"key"`
	ID  string `json:"id"`
}
