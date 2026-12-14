# ceph-drift

ceph-drift compares the configuration that a Ceph cluster declares with the configuration that each OSD uses.
It only reads. It runs these commands:

- `ceph config dump`
- `ceph osd ls`, `ceph versions`
- `ceph config show osd.N` for each OSD
- `ceph tell osd.N dump_op_pq_state` for each OSD (skip with `-no-pq`)

## Build and run

```
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o ceph-drift .
```

Copy the binary to a host that can run `ceph`. With Rook, use the toolbox pod. Then run:

```
./ceph-drift                 # text report
./ceph-drift -json           # findings as JSON
./ceph-drift -save out/      # also save the ceph outputs
./ceph-drift -from out/      # check saved outputs again
```

The exit code is 0 if nothing is found, 1 for warnings, 2 for errors, and 3 if a command fails.

## Checks

| Check | Severity | What it finds |
|---|---|---|
| `stale-scheduler-limit` | error | Queued mClock requests carry limit tags, but the configuration has no limit for that class. The OSD keeps a removed limit ([tracker 84391](https://tracker.ceph.com/issues/84391), Ceph 18 to 20). Restart the OSD. |
| `local-overrides-mon` | warn | The mon database declares a value, but the OSD uses another value from a local file, the command line, or a runtime change. With Rook, the local file is the `rook-config-override` ConfigMap. |
| `mclock-forces-sleep` | warn | The mon database sets a sleep option, but mClock sets it to 0. |
| `qos-key-ignored` | warn | A QoS option is set while the profile is not `custom`. The OSD ignores it and removes it. |
| `mon-not-applied` | warn | The mon database declares a value that the OSD does not use, for example an option that needs a restart. |
| `runtime-only` | warn | A value from `ceph tell` or `injectargs`. A restart loses it. |
| `outside-mon` | info | A value from a local file that `ceph config dump` does not show. |
| `mclock-ignores` | info | A recovery option with a value other than the default, while mClock manages it. |

## Limits

- The tool does not resolve masked entries (`host:`, `class:`) in the mon database. It skips them.
- The queue check reads the text format of `dump_op_pq_state` in Ceph 18 to 21. Ceph 21 adds the class name after the class id. The parser accepts both forms.
- The limits of the built-in profiles are those of Ceph 18 to 21. Ceph 21 did not change them.

## Test

```
go test ./...
```

The test data in `testdata/stale` uses a real scheduler dump from stage V of this study.
