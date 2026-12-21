# Reads the /statusz?format=json page of k8s-credential-provider. Run it with --arg atespace and --arg namespace.
# It gives whether that atespace is granted that namespace in the policy in force, and whether the provider reports
# an error for the file on disk. The page holds names and configuration only, never a secret value.
{
  granted: (((.policy_grants // {})[$atespace] // []) | index($namespace) != null),
  error: ((.policy_error // "") != "")
}
