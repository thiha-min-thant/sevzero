// jp: evaluate a kubectl-style jsonpath template against a JSON document,
// with the library kubectl itself uses (client-go/util/jsonpath) and the
// same number handling as apimachinery (integral numbers stay integers).
// usage: jp TEMPLATE < doc.json
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"

	"jp/jsonpath"
)

func conv(v interface{}) interface{} {
	switch t := v.(type) {
	case json.Number:
		if i, err := t.Int64(); err == nil {
			return i
		}
		f, _ := t.Float64()
		return f
	case map[string]interface{}:
		for k, x := range t {
			t[k] = conv(x)
		}
		return t
	case []interface{}:
		for i, x := range t {
			t[i] = conv(x)
		}
		return t
	}
	return v
}

func main() {
	raw, err := io.ReadAll(os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var doc interface{}
	if err := dec.Decode(&doc); err != nil {
		fmt.Fprintln(os.Stderr, "jp: not JSON:", err)
		os.Exit(2)
	}
	doc = conv(doc)
	j := jsonpath.New("jp").AllowMissingKeys(true)
	if err := j.Parse(os.Args[1]); err != nil {
		fmt.Fprintln(os.Stderr, "error: error parsing jsonpath "+os.Args[1]+", "+err.Error())
		os.Exit(1)
	}
	if err := j.Execute(os.Stdout, doc); err != nil {
		fmt.Fprintln(os.Stderr, "error: error executing jsonpath:", err)
		os.Exit(1)
	}
}
