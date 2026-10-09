package runtime

import (
	"strings"
	"testing"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func TestCheckEnv(t *testing.T) {
	sess := &session.Session{ID: "s-1", Nonce: "abc"}
	fix := &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix}
	ctf := &scenario.Spec{ID: "linux/t/ctf", Type: scenario.TypeCTF}
	tests := []struct {
		name    string
		spec    *scenario.Spec
		flag    string
		want    string // SEV_FLAG entry expected, "" for none
		wantErr string
	}{
		{"fix without flag", fix, "", "", ""},
		{"fix with flag", fix, "sev{0123456789abcdef}", "", "has no flag to submit"},
		{"ctf without flag", ctf, "", "SEV_FLAG=", ""},
		{"ctf with flag", ctf, "  sev{0123456789abcdef}\n", "SEV_FLAG=sev{0123456789abcdef}", ""},
		{"ctf with malformed flag", ctf, "SEV{0123456789ABCDEF}", "", "does not look like a flag"},
		{"ctf with a guess", ctf, "sev{}", "", "does not look like a flag"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			env, err := CheckEnv(tc.spec, sess, CheckOptions{Flag: tc.flag})
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("err = %v, want it to mention %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			var got string
			for _, kv := range env {
				if strings.HasPrefix(kv, "SEV_FLAG=") {
					got = kv
				}
			}
			if got != tc.want {
				t.Fatalf("SEV_FLAG entry = %q, want %q (env %v)", got, tc.want, env)
			}
			for _, must := range []string{"SEV_NONCE=abc", "SEV_SESSION_ID=s-1", "SEV_SCENARIO_ID=" + tc.spec.ID} {
				found := false
				for _, kv := range env {
					found = found || kv == must
				}
				if !found {
					t.Errorf("env lacks %s", must)
				}
			}
		})
	}
}
