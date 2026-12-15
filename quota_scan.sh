#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# quota_scan.sh: find every region where an instance type has Service Quotas (SageMaker ml.* types or
# EC2 types), show the current value and the latest increase request, and (only with --apply) request one.
# Service is chosen from the type: ml.* -> sagemaker; anything else (p6-b300.48xlarge, trn2.3xlarge) -> ec2.
#
# OPTIONS (short | long)
#   -p | --profile <name>     AWS CLI profile (default: "default"; always passed explicitly, never AWS_PROFILE)
#   -t | --type <type>        ml.g7e.48xlarge (SageMaker) or p6-b300.48xlarge / trn2.3xlarge (EC2) (default: ml.g7e.48xlarge)
#   -m | --match <regex>      EXTRA quota names to include on top of what --type selects (case-insensitive regex)
#   -s | --service <code>     override the service code (sagemaker | ec2)
#   -u | --usage <regex>      only quotas whose name matches, e.g. 'endpoint|training job' (default: all)
#   -r | --regions "<list>"   space separated regions (default: all enabled regions)
#   -v | --value <n>          desired quota value; without --apply this is a DRY RUN
#   -a | --apply              really send the increase requests (asks y/N first); needs --value
#   -c | --check              only show the latest request status per quota (history-by-quota API)
#   -j | --jobs <n>           parallelism for the region scan and the status checks (default: 10)
#   -h | --help               print this header
#
# COPY-PASTE EXAMPLES (run from scripts/; the account id is printed first, so check it is the one you mean)
#   ./quota_scan.sh --profile trainiumpoc                                     # scan all regions, read-only
#   ./quota_scan.sh --profile trainiumpoc --type ml.p5.48xlarge               # another SageMaker instance type
#   ./quota_scan.sh --type p6-b300.48xlarge --usage 'blocks' --value 1 --jobs 10 --check   # EC2: Capacity Block quota status
#   ./quota_scan.sh --type p6-b300.48xlarge --usage 'blocks' --regions us-east-2 --value 1 # EC2: dry run of an increase
#   ./quota_scan.sh --type p5en.48xlarge --regions us-east-2                  # EC2: family quotas + the P vCPU quotas (On-Demand, Spot)
#   ./quota_scan.sh --type p5en.48xlarge --usage 'On-Demand' --regions us-east-2   # EC2: only the vCPU quota
#   ./quota_scan.sh --type p5en.48xlarge --match 'Dedicated' --usage 'p5en' ...    # --match ADDS names; --type always applies
#   ./quota_scan.sh --usage 'endpoint|training job' --jobs 10                 # only some usage types
#   ./quota_scan.sh --regions "us-east-1 us-east-2" --usage 'training job'    # only some regions
#   ./quota_scan.sh --regions us-east-2 --usage 'training job' --value 1      # DRY RUN: show what would be requested
#   ./quota_scan.sh --regions us-east-2 --usage 'training job' --value 1 --apply   # send, then show the request status
#   ./quota_scan.sh --regions us-east-2 --usage 'training job' --check        # later: PENDING / CASE_OPENED / APPROVED / DENIED
#   ./quota_scan.sh -p trainiumpoc -t ml.g7e.48xlarge -r us-east-2 -u 'training job' -v 1 -a -j 10   # same, short forms
#   (--option=value works too, e.g. --value=1)
#
# HOW REGION DISCOVERY WORKS (SageMaker): there is no "which regions offer ml.* instances" API (EC2's
# describe-instance-type-offerings only knows EC2 types such as trn2.3xlarge, which is how the
# Trainium regions were found earlier). For SageMaker we list the quotas of each enabled region and
# keep those whose name contains the instance type, e.g. "ml.g7e.48xlarge for endpoint usage".
# If the region has such quotas, SageMaker exposes that type there. (Quota present != capacity available.)
# EC2: quotas are per FAMILY, not per size, so p6-b300.48xlarge matches names like "Concurrent P6-B300
# Capacity Blocks per account" (family = text before the dot, whole word, case-insensitive). Regions that
# really offer the type come from ec2 describe-instance-type-offerings and are listed at the end; regions
# that do not offer it are still shown if they have quotas. Capacity Block quotas are separate from the
# vCPU quotas ("Running On-Demand P instances", "All P Spot Instance Requests"); those are named after a
# letter group, so for EC2 the leading letters of the family (p5en -> P, g7e -> G, trn2 -> Trn) are matched
# in the "Running On-Demand ..." and "All ... Spot ..." quotas too. --type is ALWAYS applied; --match only adds
# more names (it never replaces or widens what --type selects, so keep it narrow).
#
# RULES: a request is skipped when the quota is already >= the value, is not adjustable, or a request
# for >= that value is already pending. Increase requests are free but large values create AWS Support
# cases and cannot be withdrawn from the CLI, so the default is a dry run. SageMaker has one quota per
# usage type (endpoint, training job, processing job, cluster, spot training, warm pool, Studio apps),
# so --value without --usage asks for all of them: use --usage.
# After --apply the script re-reads each request with
#   aws service-quotas list-requested-service-quota-change-history-by-quota ... (latest by Created)
# Output columns: region, quota name, code, current value, adjustable, latest request (status/value).
# ---------------------------------------------------------------------------
set -euo pipefail
PROFILE=${PROFILE:-default}; TYPE=${TYPE:-ml.g7e.48xlarge}; USAGE=${USAGE:-.}; SERVICE=${SERVICE:-}
REGIONS=''; WANT=''; MATCH=${MATCH:-}; APPLY=0; CHECK=0; JOBS=${JOBS:-10}
case "${1:-}" in __worker) MODE=worker; shift;; __check) MODE=check; shift;; *) MODE=main;; esac

if [ $MODE = main ]; then
  usage() { sed -n 2,40p "$0"; }
  need() { [ $# -ge 2 ] || { echo "option $1 needs a value"; exit 1; }; }
  while [ $# -gt 0 ]; do
    case $1 in
      --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}";;   # --opt=value -> --opt value
    esac
    case $1 in
      -p|--profile) need "$@"; PROFILE=$2; shift 2;;
      -t|--type)    need "$@"; TYPE=$2; shift 2;;
      -u|--usage)   need "$@"; USAGE=$2; shift 2;;
      -m|--match)   need "$@"; MATCH=$2; shift 2;;
      -s|--service) need "$@"; SERVICE=$2; shift 2;;
      -r|--regions) need "$@"; REGIONS=$2; shift 2;;
      -v|--value)   need "$@"; WANT=$2; shift 2;;
      -j|--jobs)    need "$@"; JOBS=$2; shift 2;;
      -a|--apply)   APPLY=1; shift;;
      -c|--check)   CHECK=1; shift;;
      -h|--help)    usage; exit 0;;
      *) echo "unknown option: $1"; usage; exit 1;;
    esac
  done
  if [ -z "$SERVICE" ]; then case $TYPE in ml.*) SERVICE=sagemaker;; *) SERVICE=ec2;; esac; fi
  [ $APPLY = 1 ] && [ -z "$WANT" ] && { echo "--apply needs --value <n>"; exit 1; }
fi

if [ $MODE = check ]; then  # arg: "region|name|code|..." -> one status line
  IFS='|' read -r R name code _ <<< "$1"
  st=$(aws service-quotas list-requested-service-quota-change-history-by-quota --profile "$PROFILE" --region "$R" \
       --service-code "$SERVICE" --quota-code "$code" \
       --query 'RequestedQuotas | sort_by(@, &Created) | [-1].[Status,DesiredValue,CaseId,Created]' --output text 2>&1 | tail -1)
  [ "$st" = None ] && st="no request"
  printf '%-15s %-62s %s\n' "$R" "$name" "$st"
  exit 0
fi

# Quota-name matcher: --match wins; SageMaker = literal instance type; EC2 = family as a whole word.
FAM=${TYPE%%.*}
if [ "$SERVICE" = sagemaker ]; then NAMERE=$(printf '%s' "$TYPE" | sed 's/[.]/[.]/g')
else
  LET=$(printf '%s' "$FAM" | sed 's/[^A-Za-z].*//')   # leading letters: p5en -> p, trn2 -> trn, g7e -> g
  W="(^|[^A-Za-z0-9])"; E="([^A-Za-z0-9]|\$)"
  NAMERE="$W$FAM$E|^(Running On-Demand|All).*$W$LET$E"
fi
[ -n "$MATCH" ] && NAMERE="($NAMERE)|($MATCH)"
export NAMERE
if [ $MODE = worker ]; then
  # Prints "region|name|code|value|adjustable|latest_status/desired" for each matching quota in $1,
  # plus one "region|__offered|yes/no" line for EC2 types (describe-instance-type-offerings).
  R=$1
  if [ "$SERVICE" = ec2 ] && [ "$TYPE" != "$FAM" ]; then
    o=$(aws ec2 describe-instance-type-offerings --profile "$PROFILE" --region "$R" --filters "Name=instance-type,Values=$TYPE" \
        --query 'length(InstanceTypeOfferings)' --output text 2>/dev/null || echo 0)
    [ "${o:-0}" != 0 ] && echo "$R|__offered|yes"
  fi
  q=$(aws service-quotas list-service-quotas --profile "$PROFILE" --region "$R" --service-code "$SERVICE" \
      --query "Quotas[].[QuotaName,QuotaCode,Value,Adjustable]" --output text 2>/dev/null) || exit 0
  [ -z "$q" ] && exit 0
  h=$(aws service-quotas list-requested-service-quota-change-history-by-service --profile "$PROFILE" --region "$R" \
      --service-code "$SERVICE" --query "RequestedQuotas[].[QuotaCode,Created,Status,DesiredValue]" \
      --output text 2>/dev/null || true)
  printf '%s\n' "$q" | while IFS=$'\t' read -r name code val adj; do
    echo "$name" | grep -Eiq -- "$NAMERE" || continue
    echo "$name" | grep -Eiq -- "$USAGE" || continue
    last=$(printf '%s\n' "$h" | awk -F'\t' -v c="$code" '$1==c' | sort -t$'\t' -k2 | tail -1 | awk -F'\t' '{print $3"/"$4}')
    echo "$R|$name|$code|$val|$adj|${last:--}"
  done
  exit 0
fi

echo "profile=$PROFILE type=$TYPE usage=/$USAGE/ account=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)"
[ -z "$REGIONS" ] && REGIONS=$(aws ec2 describe-regions --profile "$PROFILE" --region us-east-1 --query 'Regions[].RegionName' --output text)
OUT=$(mktemp); trap 'rm -f "$OUT"' EXIT
export PROFILE TYPE USAGE SERVICE MATCH
printf '%s\n' $REGIONS | tr '\t' '\n' | xargs -P "$JOBS" -I{} bash "$0" __worker {} > "$OUT" || true
grep -v '|__offered|' "$OUT" > "$OUT.q" || true; OFFERED=$(grep '|__offered|' "$OUT" | cut -d'|' -f1 | sort | tr '\n' ' ' || true); mv "$OUT.q" "$OUT"
sort "$OUT" | awk -F'|' '{printf "%-15s %-62s %-13s cur=%-5s adj=%-5s last=%s\n",$1,$2,$3,$4,$5,$6}'
echo "service=$SERVICE name-matcher=/$NAMERE/"
echo "regions with matching quotas: $(cut -d'|' -f1 "$OUT" | sort -u | tr '\n' ' ')"
[ "$SERVICE" = ec2 ] && [ "$TYPE" != "$FAM" ] && echo "regions that offer $TYPE: ${OFFERED:-none}"

# Latest change request per quota, straight from the by-quota history (parallel, sorted).
check_status() { xargs -P "$JOBS" -I{} bash "$0" __check {} | sort; }
if [ $CHECK = 1 ]; then echo; echo "Latest request per quota (status desired caseid created):"; check_status < "$OUT"; exit 0; fi
[ -z "$WANT" ] && exit 0

# Build the list of requests that make sense.
TODO=$(awk -F'|' -v w="$WANT" '$5=="True" && $4+0 < w+0 {
  split($6,l,"/"); if ((l[1]=="PENDING"||l[1]=="CASE_OPENED") && l[2]+0 >= w+0) next; print $1"|"$2"|"$3"|"$4}' "$OUT" | sort)
[ -z "$TODO" ] && { echo "nothing to request for value $WANT"; exit 0; }
echo; echo "Would request value $WANT for:"; echo "$TODO" | awk -F'|' '{printf "  %-15s %s (now %s)\n",$1,$2,$4}'
[ $APPLY = 1 ] || { echo "(dry run; add --apply to send)"; exit 0; }
printf 'Send %s requests? [y/N] ' "$(echo "$TODO" | wc -l | tr -d ' ')"; read -r ans; [ "$ans" = y ] || { echo aborted; exit 1; }
echo "$TODO" | while IFS='|' read -r R name code cur; do
  st=$(aws service-quotas request-service-quota-increase --profile "$PROFILE" --region "$R" --service-code "$SERVICE" \
       --quota-code "$code" --desired-value "$WANT" --query 'RequestedQuota.Status' --output text 2>&1 | tail -1)
  printf '%-15s %-62s -> %s\n' "$R" "$name" "$st"
done
echo; echo "Status of the requests just sent (re-check later with --check):"
echo "$TODO" | check_status
