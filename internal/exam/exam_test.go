package exam

import (
	"strings"
	"testing"
)

func TestExamsWithWeightsThatSumTo100(t *testing.T) {
	want := []string{"kcna", "kcsa", "cka", "ckad", "cks", "ckne", "lfcs"}
	if got := strings.Join(IDs(), " "); got != strings.Join(want, " ") {
		t.Fatalf("exams = %s, want %s", got, strings.Join(want, " "))
	}
	for _, e := range All() {
		sum := 0
		seen := map[string]bool{}
		for _, d := range e.Domains {
			sum += d.Weight
			if seen[d.Slug] {
				t.Errorf("%s: duplicate domain %s", e.ID, d.Slug)
			}
			seen[d.Slug] = true
			if !RefPattern.MatchString(e.ID + "/" + d.Slug) {
				t.Errorf("%s/%s is not a valid reference", e.ID, d.Slug)
			}
			if slugOf(d.Name) != d.Slug {
				t.Errorf("%s: slug %q does not derive from name %q (want %q)", e.ID, d.Slug, d.Name, slugOf(d.Name))
			}
			if d.Weight <= 0 || len(d.Competencies) == 0 {
				t.Errorf("%s/%s needs a weight and competencies", e.ID, d.Slug)
			}
		}
		if sum != 100 {
			t.Errorf("%s: domain weights sum to %d, want 100", e.ID, sum)
		}
		if e.Format != FormatHandsOn && e.Format != FormatMultipleChoice {
			t.Errorf("%s: format %q", e.ID, e.Format)
		}
		if e.Minutes <= 0 || e.Revision == "" || e.Name == "" {
			t.Errorf("%s: incomplete entry", e.ID)
		}
		// What the Linux Foundation's FAQs state: 75% and sixty questions
		// for a multiple-choice exam, 66% or 67% for CKA, CKAD and CKS,
		// nothing yet for CKNE.
		switch {
		case e.Format == FormatMultipleChoice && (e.PassMark != 75 || e.Questions != 60):
			t.Errorf("%s: pass mark %d and %d questions, want 75 and 60", e.ID, e.PassMark, e.Questions)
		case e.Format == FormatHandsOn && (e.Questions != 0 || e.PassMark < 0 || e.PassMark > 67):
			t.Errorf("%s: pass mark %d, questions %d", e.ID, e.PassMark, e.Questions)
		}
	}
}

// slugOf is the documented rule: lowercase, anything that is not a letter
// or digit becomes a dash, dashes collapse.
func slugOf(name string) string {
	var b strings.Builder
	dash := false
	for _, r := range strings.ToLower(name) {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			dash = false
		default:
			if !dash && b.Len() > 0 {
				b.WriteByte('-')
				dash = true
			}
		}
	}
	return strings.TrimSuffix(b.String(), "-")
}

func TestSplitRef(t *testing.T) {
	e, d, err := SplitRef("ckne/service-networking-and-dns")
	if err != nil {
		t.Fatal(err)
	}
	if e.ID != "ckne" || d.Weight != 25 {
		t.Fatalf("got %s %d", e.ID, d.Weight)
	}
	e, d, err = SplitRef("lfcs/operations-deployment")
	if err != nil {
		t.Fatal(err)
	}
	if e.ID != "lfcs" || d.Weight != 25 {
		t.Fatalf("got %s %d", e.ID, d.Weight)
	}
	for ref, want := range map[string]string{
		"CKNE/observability": "must look like",
		"rhcsa/storage":      "unknown exam",
		"cka/observability":  "has no domain",
		"lfcs/observability": "has no domain",
		"cka":                "must look like",
	} {
		if _, _, err := SplitRef(ref); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("SplitRef(%q) = %v, want an error containing %q", ref, err, want)
		}
	}
	if _, ok := Lookup(" CKA "); !ok {
		t.Error("Lookup should ignore case and spaces")
	}
}
