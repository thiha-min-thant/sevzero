package main

import (
	"os"
	"path/filepath"

	"github.com/spf13/cobra"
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

For the six Kubestronaut exams, sev exam shows what there is to practise
per curriculum domain and how much of it you have done cleanly, and sev
quiz asks the multiple-choice questions for the two associate exams.`,
		SilenceUsage:  true,
		SilenceErrors: true,
	}
	root.PersistentFlags().StringVar(&opts.scenariosDir, "scenarios", defaultScenariosDir(), "directory containing scenarios (env SEV_SCENARIOS)")
	root.PersistentFlags().StringVar(&opts.quizzesDir, "quizzes", defaultQuizzesDir(), "directory containing question banks (env SEV_QUIZZES)")
	root.PersistentFlags().StringVar(&opts.home, "home", defaultHome(), "directory for sessions and run records (env SEV_HOME)")

	a := newApp(opts)
	root.AddCommand(
		newListCmd(a),
		newStartCmd(a),
		newShellCmd(a),
		newCheckCmd(a),
		newHintCmd(a),
		newStopCmd(a),
		newValidateCmd(a),
		newExamCmd(a),
		newQuizCmd(a),
		newMockCmd(a),
		newVersionCmd(),
	)
	return root
}

func defaultScenariosDir() string {
	if v := os.Getenv("SEV_SCENARIOS"); v != "" {
		return v
	}
	return "scenarios"
}

func defaultQuizzesDir() string {
	if v := os.Getenv("SEV_QUIZZES"); v != "" {
		return v
	}
	return "quizzes"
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
