# The rights questions of the check, for every clean-up policy that is not suspended (see access.jq for what is asked).
# Run by check.sh as   jq -nc -L <dir of access.jq> -f questions.jq --slurpfile lists <file of {"items":[...]} documents>
# Output: one object per question (check.sh keeps the distinct ones).
include "access";
$lists[].items[]?
| select(.spec.suspend != true)
| policyQuestions
| select(. != null)
| .[]
