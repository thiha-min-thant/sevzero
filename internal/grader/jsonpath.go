package grader

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
)

// queryJSON resolves a dot-and-bracket path against a decoded JSON document.
// Supported syntax:
//   - dot keys:         spec.replicas, status.phase
//   - bracketed keys:   metadata.annotations["sevzero.dev/nonce"]
//   - array indices:    items[0].metadata.name, spec.containers[1].image
func queryJSON(raw []byte, path string) (any, bool, error) {
	var doc any
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, false, fmt.Errorf("parse json: %w", err)
	}
	tokens, err := parsePath(path)
	if err != nil {
		return nil, false, err
	}
	cur := doc
	for _, tok := range tokens {
		if cur == nil {
			return nil, false, nil
		}
		if tok.isIndex {
			arr, ok := cur.([]any)
			if !ok || tok.index < 0 || tok.index >= len(arr) {
				return nil, false, nil
			}
			cur = arr[tok.index]
			continue
		}
		obj, ok := cur.(map[string]any)
		if !ok {
			return nil, false, nil
		}
		val, exists := obj[tok.key]
		if !exists {
			return nil, false, nil
		}
		cur = val
	}
	return cur, true, nil
}

type pathToken struct {
	key     string
	index   int
	isIndex bool
}

func parsePath(path string) ([]pathToken, error) {
	path = strings.TrimSpace(path)
	path = strings.TrimPrefix(path, "$.")
	path = strings.TrimPrefix(path, ".")
	if path == "" {
		return nil, fmt.Errorf("empty json path")
	}

	var tokens []pathToken
	i := 0
	for i < len(path) {
		switch path[i] {
		case '.':
			i++
		case '[':
			end := strings.IndexByte(path[i:], ']')
			if end < 0 {
				return nil, fmt.Errorf("unclosed '[' in path %q", path)
			}
			inner := strings.TrimSpace(path[i+1 : i+end])
			if len(inner) >= 2 && ((inner[0] == '"' && inner[len(inner)-1] == '"') || (inner[0] == '\'' && inner[len(inner)-1] == '\'')) {
				tokens = append(tokens, pathToken{key: inner[1 : len(inner)-1]})
			} else {
				idx, err := strconv.Atoi(inner)
				if err != nil || idx < 0 {
					return nil, fmt.Errorf("invalid array index %q in path %q", inner, path)
				}
				tokens = append(tokens, pathToken{index: idx, isIndex: true})
			}
			i += end + 1
		default:
			start := i
			for i < len(path) && path[i] != '.' && path[i] != '[' {
				i++
			}
			tokens = append(tokens, pathToken{key: path[start:i]})
		}
	}
	if len(tokens) == 0 {
		return nil, fmt.Errorf("empty json path")
	}
	return tokens, nil
}

func stringifyJSONValue(v any) string {
	switch val := v.(type) {
	case nil:
		return ""
	case string:
		return val
	case bool:
		return strconv.FormatBool(val)
	case float64:
		if val == float64(int64(val)) {
			return strconv.FormatInt(int64(val), 10)
		}
		return strconv.FormatFloat(val, 'f', -1, 64)
	default:
		b, err := json.Marshal(val)
		if err != nil {
			return fmt.Sprint(val)
		}
		return string(b)
	}
}

func asFloat64(v any) (float64, bool) {
	switch val := v.(type) {
	case float64:
		return val, true
	case int:
		return float64(val), true
	case int64:
		return float64(val), true
	case string:
		f, err := strconv.ParseFloat(strings.TrimSpace(val), 64)
		return f, err == nil
	default:
		return 0, false
	}
}
