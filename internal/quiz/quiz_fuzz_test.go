package quiz

import (
	"os"
	"path/filepath"
	"testing"
)

func FuzzLoad(f *testing.F) {
	f.Add([]byte(`spec_version: 1
exam: kcna
questions:
  - id: sample-q
    domain: kubernetes-fundamentals
    question: Which component stores cluster state in Kubernetes?
    options:
      - etcd
      - kube-proxy
      - kube-scheduler
      - coredns
    answer: 1
    explanation: etcd is the distributed key-value store backing Kubernetes state.
    reference: https://kubernetes.io/docs/concepts/overview/components/
`))
	f.Add([]byte("spec_version: 1\nexam: kcna\nquestions: []\n"))
	f.Add([]byte(":::not-valid-yaml:::"))
	f.Add([]byte{})

	f.Fuzz(func(t *testing.T, data []byte) {
		path := filepath.Join(t.TempDir(), "fuzz.yaml")
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		bank, err := Load(path)
		if err != nil {
			return
		}
		for i := range bank.Questions {
			q := &bank.Questions[i]
			if len(q.Options) != OptionCount {
				t.Fatalf("question %q has %d options, want %d", q.ID, len(q.Options), OptionCount)
			}
			if q.Answer < 1 || q.Answer > OptionCount {
				t.Fatalf("question %q has out-of-range answer %d", q.ID, q.Answer)
			}
			_ = q.Correct()
		}
	})
}
