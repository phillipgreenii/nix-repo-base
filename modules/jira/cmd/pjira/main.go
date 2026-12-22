// Command pjira is a generic, tenant-agnostic Atlassian Jira access tool.
// It hard-codes no tenant, credential location, or OS-specific behavior;
// all of those are supplied as configuration (see modules/jira/README.md).
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/phillipgreenii/nix-repo-base/modules/jira/pkg/pjira"
	"github.com/spf13/cobra"
)

// exitCodeError carries a desired process exit code (and an optional stderr
// message) up to main(). RunE returns it instead of calling os.Exit directly,
// so cobra runs its normal teardown and the exit-code mapping stays unit-
// testable (bead pg2-yfjm7). An empty msg means "exit with code, print nothing"
// (used for the auth-status states, whose human line is already on stdout).
type exitCodeError struct {
	code int
	msg  string
}

func (e exitCodeError) Error() string { return e.msg }

// osRunner backs the command secret source in production (exec'd directly, no shell).
type osRunner struct{}

func (osRunner) Run(ctx context.Context, argv []string) ([]byte, error) {
	return exec.CommandContext(ctx, argv[0], argv[1:]...).Output()
}

func defaultConfigPath() string {
	if x := os.Getenv("XDG_CONFIG_HOME"); x != "" {
		return filepath.Join(x, "pjira", "config.toml")
	}
	if h, err := os.UserHomeDir(); err == nil {
		return filepath.Join(h, ".config", "pjira", "config.toml")
	}
	return ""
}

// resolveConfig composes precedence defaults -> file -> env.
func resolveConfig(cmd *cobra.Command) (pjira.Config, error) {
	path, _ := cmd.Flags().GetString("config")
	if path == "" {
		path = defaultConfigPath()
	}
	fileCfg, err := pjira.LoadFile(path)
	if err != nil {
		return pjira.Config{}, err
	}
	envCfg := pjira.Config{
		BaseURL: os.Getenv("JIRA_BASE_URL"),
		Email:   os.Getenv("JIRA_EMAIL"),
	}
	cfg := pjira.DefaultConfig().Merge(fileCfg).Merge(envCfg)
	if cfg.BaseURL == "" {
		return pjira.Config{}, fmt.Errorf("pjira: base_url not configured (set JIRA_BASE_URL, --config, or config file)")
	}
	if cfg.Email == "" {
		return pjira.Config{}, fmt.Errorf("pjira: email not configured (set JIRA_EMAIL, --config, or config file)")
	}
	return cfg, nil
}

func newClient(cmd *cobra.Command) (*pjira.Client, pjira.Config, error) {
	cfg, err := resolveConfig(cmd)
	if err != nil {
		return nil, cfg, err
	}
	src, err := pjira.NewSecretSource(cfg.Secret, osRunner{})
	if err != nil {
		return nil, cfg, err
	}
	token, err := src.Token(cmd.Context())
	if err != nil {
		return nil, cfg, err
	}
	return withRateLimitLine(cmd, pjira.NewClient(cfg.BaseURL, cfg.Email, token)), cfg, nil
}

// rateLimitPrefix starts every rate-limit line pjira writes to stderr; what
// follows it is one compact JSON object (a pjira.RateLimit). Callers select the
// lines by this prefix and ignore every other stderr line.
const rateLimitPrefix = "pjira-ratelimit: "

// withRateLimitLine makes c write one rateLimitPrefix line to stderr per HTTP
// response that carried Atlassian rate-limit headers. It goes to stderr so the
// stdout JSON contract stays untouched, and it is written as the response
// arrives, so it precedes (and survives) a failure's own error message.
func withRateLimitLine(cmd *cobra.Command, c *pjira.Client) *pjira.Client {
	errOut := cmd.ErrOrStderr()
	c.OnRateLimit = func(rl pjira.RateLimit) {
		b, err := json.Marshal(rl)
		if err != nil {
			return
		}
		fmt.Fprintf(errOut, "%s%s\n", rateLimitPrefix, b)
	}
	return c
}

func writeJSON(cmd *cobra.Command, v any) error {
	enc := json.NewEncoder(cmd.OutOrStdout())
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}

func newIssueCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "issue <KEY>",
		Short: "Fetch one issue as JSON",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			c, _, err := newClient(cmd)
			if err != nil {
				return err
			}
			iss, err := c.GetIssue(cmd.Context(), args[0])
			if err != nil {
				return err
			}
			return writeJSON(cmd, iss)
		},
	}
}

func newSearchCmd() *cobra.Command {
	var jql, expand, cursor string
	var limit, maxPages int
	var all bool
	c := &cobra.Command{
		Use:   "search",
		Short: "JQL search; writes {items,truncated,next_page_token?} JSON",
		RunE: func(cmd *cobra.Command, _ []string) error {
			if strings.TrimSpace(jql) == "" {
				return fmt.Errorf("pjira search: --jql is required")
			}
			if all && strings.TrimSpace(cursor) != "" {
				return fmt.Errorf("pjira search: --all and --cursor are mutually exclusive")
			}
			cl, cfg, err := newClient(cmd)
			if err != nil {
				return err
			}
			if limit == 0 {
				limit = cfg.DefaultLimit
			}
			var exp pjira.ExpandOpts
			for _, e := range strings.Split(expand, ",") {
				switch strings.TrimSpace(e) {
				case "changelog":
					exp.Changelog = true
				case "comments":
					exp.Comments = true
				}
			}
			if all {
				res, err := cl.SearchAll(cmd.Context(), jql, limit, exp, maxPages)
				if err != nil {
					return err
				}
				if res.Truncated {
					fmt.Fprintf(cmd.ErrOrStderr(), "pjira search: result truncated at max-pages=%d (%d items returned; more remain)\n", maxPages, len(res.Items))
				}
				return writeJSON(cmd, res)
			}
			res, err := cl.SearchPage(cmd.Context(), jql, limit, exp, strings.TrimSpace(cursor))
			if err != nil {
				return err
			}
			return writeJSON(cmd, res)
		},
	}
	c.Flags().StringVar(&jql, "jql", "", "JQL query (required)")
	c.Flags().IntVar(&limit, "limit", 0, "max results per page (0 = config default)")
	c.Flags().StringVar(&expand, "expand", "", "comma-separated: changelog,comments")
	c.Flags().StringVar(&cursor, "cursor", "", "fetch the single page at this nextPageToken")
	c.Flags().BoolVar(&all, "all", false, "fetch all pages (loops nextPageToken to completeness)")
	c.Flags().IntVar(&maxPages, "max-pages", pjira.DefaultMaxSearchPages, "safety cap on pages fetched by --all")
	_ = c.Flags().MarkHidden("max-pages")
	return c
}

func newCreateCmd() *cobra.Command {
	var project, issueType, summary, description string
	var linkFlags []string
	c := &cobra.Command{
		Use:   "create",
		Short: "Create a new issue; writes {key,url} JSON",
		RunE: func(cmd *cobra.Command, _ []string) error {
			if strings.TrimSpace(project) == "" {
				return fmt.Errorf("pjira create: --project is required")
			}
			if strings.TrimSpace(issueType) == "" {
				return fmt.Errorf("pjira create: --type is required")
			}
			if strings.TrimSpace(summary) == "" {
				return fmt.Errorf("pjira create: --summary is required")
			}
			var links []pjira.LinkSpec
			for _, lf := range linkFlags {
				ls, err := parseLinkFlag(lf)
				if err != nil {
					return err
				}
				links = append(links, ls)
			}
			cl, _, err := newClient(cmd)
			if err != nil {
				return err
			}
			res, err := cl.CreateIssue(cmd.Context(), pjira.CreateIssueRequest{
				Project:     project,
				IssueType:   issueType,
				Summary:     summary,
				Description: description,
				Links:       links,
			})
			if err != nil {
				if res != nil {
					// The issue exists; keep its key on stdout so the caller can finish the links.
					_ = writeJSON(cmd, res)
				}
				return err
			}
			return writeJSON(cmd, res)
		},
	}
	c.Flags().StringVar(&project, "project", "", "project key (required)")
	c.Flags().StringVar(&issueType, "type", "", "issue type name (required)")
	c.Flags().StringVar(&summary, "summary", "", "issue summary (required)")
	c.Flags().StringVar(&description, "description", "", "issue description, plain text (encoded to ADF)")
	c.Flags().StringArrayVar(&linkFlags, "link", nil, "link the new issue, repeatable: TYPE:DIRECTION:OTHER-KEY (DIRECTION inward|outward; TYPE is the raw Jira link type name)")
	return c
}

// parseLinkFlag parses TYPE:DIRECTION:KEY, splitting from the right so a link
// type name that itself contains a colon still parses.
func parseLinkFlag(v string) (pjira.LinkSpec, error) {
	last := strings.LastIndex(v, ":")
	if last < 0 {
		return pjira.LinkSpec{}, fmt.Errorf("pjira create: --link %q: want TYPE:DIRECTION:KEY", v)
	}
	rest, key := v[:last], strings.TrimSpace(v[last+1:])
	mid := strings.LastIndex(rest, ":")
	if mid < 0 {
		return pjira.LinkSpec{}, fmt.Errorf("pjira create: --link %q: want TYPE:DIRECTION:KEY", v)
	}
	typ, dir := strings.TrimSpace(rest[:mid]), strings.TrimSpace(rest[mid+1:])
	if typ == "" || key == "" || (dir != pjira.DirectionInward && dir != pjira.DirectionOutward) {
		return pjira.LinkSpec{}, fmt.Errorf("pjira create: --link %q: want TYPE:DIRECTION:KEY with DIRECTION inward or outward", v)
	}
	return pjira.LinkSpec{Type: typ, Direction: dir, Other: key}, nil
}

func newLinkCreateCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "link-create <KEY> <TYPE> <inward|outward> <OTHER-KEY>",
		Short: "Link two issues by raw Jira link type name; writes {key,type,direction,other} JSON",
		Long: "Link KEY to OTHER-KEY. TYPE is the raw Jira link type name (for example Blocks). " +
			"DIRECTION says which side OTHER-KEY is on, as in the `links` of `pjira issue`: " +
			"`outward` makes OTHER-KEY the outward issue (`link-create A Blocks outward B` = A blocks B).",
		Args: cobra.ExactArgs(4),
		RunE: func(cmd *cobra.Command, args []string) error {
			c, _, err := newClient(cmd)
			if err != nil {
				return err
			}
			res, err := c.CreateLink(cmd.Context(), pjira.CreateLinkRequest{Key: args[0], Type: args[1], Direction: args[2], Other: args[3]})
			if err != nil {
				return err
			}
			return writeJSON(cmd, res)
		},
	}
}

func newLinkDeleteCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "link-delete <LINK-ID>",
		Short: "Delete an issue link by its id (links[].id from `pjira issue`); writes {id,deleted} JSON",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			c, _, err := newClient(cmd)
			if err != nil {
				return err
			}
			res, err := c.DeleteLink(cmd.Context(), args[0])
			if err != nil {
				return err
			}
			return writeJSON(cmd, res)
		},
	}
}

func newLinkTypesCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "link-types",
		Short: "List the instance's issue link types; writes {items:[{id,name,inward,outward}]} JSON sorted by name",
		Long: "List every issue link type the Jira instance declares. `name` is the TYPE that " +
			"link-create and create --link take and that `pjira issue` reports in links[].type; " +
			"inward and outward are the type's own wording for each side.",
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			c, _, err := newClient(cmd)
			if err != nil {
				return err
			}
			res, err := c.LinkTypes(cmd.Context())
			if err != nil {
				return err
			}
			return writeJSON(cmd, res)
		},
	}
}

func newTransitionCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "transition <KEY> <TO>",
		Short: "Transition an issue to a target workflow state; writes {key,to} JSON",
		Args:  cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			c, _, err := newClient(cmd)
			if err != nil {
				return err
			}
			res, err := c.Transition(cmd.Context(), args[0], args[1])
			if err != nil {
				return err
			}
			return writeJSON(cmd, res)
		},
	}
}

func newCommentCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "comment <KEY> <BODY>",
		Short: "Add a plain-text comment to an issue (ADF-encoded); writes {key,id} JSON",
		Args:  cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			c, _, err := newClient(cmd)
			if err != nil {
				return err
			}
			res, err := c.AddComment(cmd.Context(), args[0], args[1])
			if err != nil {
				return err
			}
			return writeJSON(cmd, res)
		},
	}
}

func newAuthStatusCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "auth-status",
		Short: "Check credential validity",
		RunE: func(cmd *cobra.Command, _ []string) error {
			cfg, err := resolveConfig(cmd)
			if err != nil {
				return err
			}
			src, err := pjira.NewSecretSource(cfg.Secret, osRunner{})
			if err != nil {
				return err
			}
			token, terr := src.Token(cmd.Context())
			if terr != nil || token == "" {
				fmt.Fprintln(cmd.OutOrStdout(), pjira.AuthMissing)
				return exitCodeError{code: 3}
			}
			cl := withRateLimitLine(cmd, pjira.NewClient(cfg.BaseURL, cfg.Email, token))
			state, statusErr := cl.AuthStatus(cmd.Context())
			fmt.Fprintln(cmd.OutOrStdout(), state)
			switch state {
			case pjira.AuthOK:
				return nil
			case pjira.AuthForbidden:
				return exitCodeError{code: 4}
			case pjira.AuthUnauthenticated:
				return exitCodeError{code: 5}
			default:
				// AuthError, incl. a transport failure: surface the underlying
				// cause on stderr (no longer discarded) before exiting 1.
				if statusErr != nil {
					return exitCodeError{code: 1, msg: fmt.Sprintf("pjira auth-status: %v", statusErr)}
				}
				return exitCodeError{code: 1}
			}
		},
	}
}

// NewRootCmd builds the pjira CLI root with all subcommands attached.
func NewRootCmd() *cobra.Command {
	root := &cobra.Command{
		Use:           "pjira",
		Short:         "Generic Atlassian Jira access tool (issues, search, comments, transitions, links, auth-status)",
		SilenceUsage:  true,
		SilenceErrors: true,
	}
	root.PersistentFlags().String("config", "", "path to config TOML (default: $XDG_CONFIG_HOME/pjira/config.toml)")
	root.AddCommand(newIssueCmd(), newSearchCmd(), newAuthStatusCmd(), newCreateCmd(), newTransitionCmd(), newCommentCmd(), newLinkCreateCmd(), newLinkDeleteCmd(), newLinkTypesCmd())
	return root
}

func main() {
	err := NewRootCmd().Execute()
	if err == nil {
		return
	}
	// A command that wants a specific exit code returns an exitCodeError; honor
	// its code and print its message only when non-empty. Everything else is a
	// generic failure (exit 1).
	var ec exitCodeError
	if errors.As(err, &ec) {
		if ec.msg != "" {
			fmt.Fprintln(os.Stderr, ec.msg)
		}
		os.Exit(ec.code)
	}
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
