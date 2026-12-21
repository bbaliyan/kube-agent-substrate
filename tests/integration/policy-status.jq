# Reads the /statusz?format=json page of k8s-credential-provider. Run it with --arg atespace and --arg namespace.
# It gives whether that atespace is granted that namespace in the policy in force, and whether the provider reports
# an error for the file on disk. The page holds names and configuration only, never a secret value.
# It refuses a page that cannot show a policy. A null or missing policy_grants means the provider runs with no
# namespace authorization, so the reload cannot be observed. An empty object is a valid, empty policy.
def refuse($what): error($what);
if type != "object" then refuse("the page must be a JSON object, got " + type)
elif (.policy_grants | type) != "object" then
  refuse("policy_grants is " + (.policy_grants | type) + ", expected an object (null means the authorization is disabled)")
elif (.policy_grants | all(.[]; type == "array" and all(.[]; type == "string"))) | not then
  refuse("every grant must be a list of namespace names")
elif has("policy_error") and (.policy_error | type) != "string" then refuse("policy_error must be a string when present, got " + (.policy_error | type))
else {
  granted: ((.policy_grants[$atespace] // []) | index($namespace) != null),
  error: ((.policy_error // "") != "")
}
end
