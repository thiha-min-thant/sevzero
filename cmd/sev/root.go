package main

import (
	"os"
	"path/filepath"

	"github.com/spf13/cobra"
)

// Command group IDs shown in `sev --help`.
const (
	groupLab   = "lab"
	groupExams = "exams"
	groupTools = "tools"
)

// Exit codes. Scripts and CI rely on them.
const (
	exitCodeOK    = 0
	exitCodeFail  = 1 // a check failed or a validation deviated
	exitCodeError = 2 // sev itself could not do its job
)

// exitError carries a specific process exit code out of a command.
type exitError struct {
	code int
	msg  string
}

func (e *exitError) Error() string { return e.msg }

// options holds the global flags shared by every command.
type options struct {
	scenariosDir string
	quizzesDir   string
	home         string
}

func newRootCmd() *cobra.Command {
	opts := &options{}
	root := &cobra.Command{
		Use:   "sev",
		Short: "Practice Linux and Kubernetes troubleshooting in broken sandboxes",
		Long: `sev starts a deliberately broken environment, gives you a shell, and grades
your fix. Linux scenarios run in a hardened container; Kubernetes scenarios
run in a throwaway kind cluster with its own kubeconfig.

Run sev doctor first to check that your scenarios, quizzes, Docker daemon,
and optional Kubernetes tools are ready. For the six Kubestronaut exams,
sev exam shows your scorecard per curriculum domain, sev quiz asks
multiple-choice questions for the two associate exams, and sev mock runs
timed mock papers and hands-on sittings.`,
		Example: `  sev init                               # download scenarios and quizzes
  sev doctor                             # check local prerequisites
  sev list                               # browse available scenarios
  sev start linux/process/runaway-logger # start a scenario and open a shell
  sev exam                               # view Kubestronaut readiness
  sev mock cka                           # start a timed hands-on mock`,
		SilenceUsage:  true,
		SilenceErrors: true,
	}
	root.PersistentFlags().StringVar(&opts.scenariosDir, "scenarios", defaultScenariosDir(), "directory containing scenarios (env SEV_SCENARIOS)")
	root.PersistentFlags().StringVar(&opts.quizzesDir, "quizzes", defaultQuizzesDir(), "directory containing question banks (env SEV_QUIZZES)")
	root.PersistentFlags().StringVar(&opts.home, "home", defaultHome(), "directory for sessions and run records (env SEV_HOME)")

	root.AddGroup(
		&cobra.Group{ID: groupLab, Title: "Lab:"},
		&cobra.Group{ID: groupExams, Title: "Exams:"},
		&cobra.Group{ID: groupTools, Title: "Tools:"},
	)

	a := newApp(opts)
	root.AddCommand(
		newListCmd(a),
		newStartCmd(a),
		newShellCmd(a),
		newCheckCmd(a),
		newHintCmd(a),
		newStopCmd(a),
		newExamCmd(a),
		newNextCmd(a),
		newQuizCmd(a),
		newMockCmd(a),
		newHistoryCmd(a),
		newReviewCmd(a),
		newInitCmd(a),
		newDoctorCmd(a),
		newValidateCmd(a),
		newVersionCmd(),
	)
	return root
}

func defaultScenariosDir() string {
	return defaultAssetDir("SEV_SCENARIOS", "scenarios")
}

func defaultQuizzesDir() string {
	return defaultAssetDir("SEV_QUIZZES", "quizzes")
}

func defaultAssetDir(envKey, subdir string) string {
	if v := os.Getenv(envKey); v != "" {
		return v
	}
	if isDir(subdir) {
		return subdir
	}
	candidate := filepath.Join(defaultHome(), "repo", subdir)
	if isDir(candidate) {
		return candidate
	}
	return subdir
}

func isDir(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.IsDir()
}

func defaultHome() string {
	if v := os.Getenv("SEV_HOME"); v != "" {
		return v
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ".sevzero"
	}
	return filepath.Join(home, ".sevzero")
}
