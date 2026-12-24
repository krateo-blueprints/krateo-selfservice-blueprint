# Shared by questions.jq and evaluate.jq (jq `include "access";`): which questions the rights check asks for ONE clean-up policy.
# Questions are the (verb, group, resource, namespace) a policy needs: `list` and `delete` on every (group, resource) of
# spec.matchConstraints.resourceRules in every namespace it reaches. A NamespacedDeletingPolicy reaches its own namespace; a
# DeletingPolicy reaches the namespaces named by spec.matchConstraints.namespaceSelector (the label kubernetes.io/metadata.name, as
# matchLabels or an In expression), or the whole cluster (namespace "") when it has no selector. A selector that names no namespace
# that way cannot be turned into questions (policyQuestions is null): the policy is then unknown, never ok.
def nsname: "kubernetes.io/metadata.name";
# null = the namespaces cannot be named; [] is not used; [""] = cluster-wide
def namespaces:
  if .kind == "NamespacedDeletingPolicy" then [.metadata.namespace]
  else (.spec.matchConstraints.namespaceSelector // {}) as $s
    | if ($s | length) == 0 then [""]
      else ([($s.matchLabels // {})[nsname] | select(. != null)]
            + [($s.matchExpressions // [])[] | select(.key == nsname and .operator == "In") | .values[]?]) as $n
        | if ($s.matchExpressions // [] | map(select(.key != nsname or .operator != "In")) | length) > 0 or (($s.matchLabels // {}) | del(.[nsname]) | length) > 0 or ($n | length) == 0 then null
          else $n | unique end
      end
  end;
# every question of one policy as {key, verb, group, resource, subresource, namespace}; null when its namespaces cannot be named
def policyQuestions:
  (namespaces) as $ns
  | if $ns == null then null
    else [ (.spec.matchConstraints.resourceRules // [])[] as $rule
         | ($rule.apiGroups // [])[] as $g
         | ($rule.resources // [])[] as $res
         | $ns[] as $n
         | ("list", "delete") as $verb
         | ($res | split("/")) as $parts
         | {key: ($verb + "|" + $g + "|" + $res + "|" + $n), verb: $verb, group: $g, resource: $parts[0], subresource: ($parts[1] // ""), namespace: $n} ]
    end;
