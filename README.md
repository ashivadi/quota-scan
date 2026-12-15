# quota-scan

One bash script that finds every AWS region where an instance type has Service Quotas, shows the
current value and latest increase request, and can request increases. Works for SageMaker types
(`ml.g7e.48xlarge`) and EC2 types (`p6-b300.48xlarge`, `trn2.3xlarge`).

Read-only by default; `--value N` is a dry run; `--apply` sends requests after a y/N prompt;
`--check` shows request status (PENDING / CASE_OPENED / APPROVED / DENIED).

Needs: bash, AWS CLI v2, `service-quotas:*` read access (write for `--apply`).
The first output line prints the account id, so check it is the account you mean.
Replace `default` with your AWS CLI profile name (or drop `--profile` to use `default`).

## Get started

```bash
git clone git@github.com:ashivadi/quota-scan.git && cd quota-scan
```

```bash
./quota_scan.sh --help
```

## Scan (read-only)

All regions, SageMaker `ml.g7e.48xlarge` (the default type):

```bash
./quota_scan.sh --profile default
```

Another SageMaker type:

```bash
./quota_scan.sh --profile default --type ml.p5.48xlarge
```

EC2 type (quotas are per family; also lists the regions that really offer the type):

```bash
./quota_scan.sh --profile default --type p6-b300.48xlarge --usage 'blocks'
```

Trainium on EC2:

```bash
./quota_scan.sh --profile default --type trn2.3xlarge --usage 'blocks'
```

Only some usage types, or only some regions:

```bash
./quota_scan.sh --usage 'endpoint|training job' --jobs 10
```

```bash
./quota_scan.sh --regions "us-east-1 us-east-2" --usage 'training job'
```

EC2 family quotas plus the vCPU quotas of that family (Running On-Demand, All Spot). No regex needed:

```bash
./quota_scan.sh --type p5en.48xlarge --regions "us-east-2 us-west-2"
```

Only the vCPU quota of that family:

```bash
./quota_scan.sh --type p5en.48xlarge --usage 'On-Demand' --regions us-east-2
```

`--type` is always applied. `--match` only ADDS extra quota names on top, so keep it narrow
(a pattern like `'Capacity Block'` adds the Capacity Block quotas of every family):

```bash
./quota_scan.sh --type p5en.48xlarge --match 'Dedicated' --usage 'p5en' --regions us-east-2
```

## Check the status of requests

Shows the latest request per quota: PENDING / CASE_OPENED / APPROVED / DENIED / CASE_CLOSED.

```bash
./quota_scan.sh --type p6-b300.48xlarge --usage 'blocks' --jobs 10 --check
```

```bash
./quota_scan.sh --regions us-east-2 --usage 'training job' --check
```

## Request an increase

Dry run first: shows what would be requested and sends nothing.

```bash
./quota_scan.sh --regions us-east-2 --usage 'training job' --value 1
```

Send it (asks y/N, then shows the status of each request):

```bash
./quota_scan.sh --regions us-east-2 --usage 'training job' --value 1 --apply
```

Same thing in short forms:

```bash
./quota_scan.sh -p default -t ml.g7e.48xlarge -r us-east-2 -u 'training job' -v 1 -a -j 10
```

Requests are skipped when the quota is already at or above the value, is not adjustable, or a request
for that value or more is already pending. Large values can open AWS Support cases, and requests cannot be
withdrawn from the CLI.

## Options

| Short | Long | Meaning |
|---|---|---|
| `-p` | `--profile` | AWS CLI profile (default `default`) |
| `-t` | `--type` | `ml.*` (SageMaker) or an EC2 type such as `p5en.48xlarge`; always applied (default `ml.g7e.48xlarge`) |
| `-u` | `--usage` | regex on the quota name, e.g. `'endpoint\|training job'`, `'blocks'` |
| `-m` | `--match` | extra quota names to include on top of what `--type` selects (case-insensitive regex) |
| `-s` | `--service` | override the service code (`sagemaker` or `ec2`) |
| `-r` | `--regions` | space-separated regions (default: all enabled) |
| `-v` | `--value` | desired quota value; a dry run unless `--apply` |
| `-a` | `--apply` | send the increase requests |
| `-c` | `--check` | show the latest request status per quota |
| `-j` | `--jobs` | parallelism (default 10) |
| `-h` | `--help` | print the script header |
