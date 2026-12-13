// Command ceph-drift compares the configuration that a Ceph cluster declares
// with the configuration that each OSD uses.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
)

func main() {
	cephBin := flag.String("ceph", "ceph", "path of the ceph command")
	from := flag.String("from", "", "read saved outputs from this directory instead of running ceph")
	save := flag.String("save", "", "save the ceph outputs to this directory")
	noPQ := flag.Bool("no-pq", false, "do not read the mClock queues (dump_op_pq_state)")
	asJSON := flag.Bool("json", false, "print the findings as JSON")
	flag.Parse()

	var src Source
	if *from != "" {
		src = DirSource{Dir: *from}
	} else {
		src = &CLISource{Bin: *cephBin, SaveDir: *save}
	}
	snap, err := Collect(src, !*noPQ)
	if err != nil {
		fmt.Fprintln(os.Stderr, "ceph-drift:", err)
		os.Exit(3)
	}
	findings := Check(snap)

	if *asJSON {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(findings)
	} else {
		printText(os.Stdout, snap, findings)
	}
	os.Exit(exitCode(findings))
}
