### Changed
- **User names are quoted in the generated values and limited to a documented set of characters.** `childAdmin.username` takes up to
  255 characters without control characters or line breaks. `childKrateo.ssoFederation.username`, and any name that becomes an
  account, takes what Keycloak accepts in a user name: no white space, control characters or ``<>&"'$%!#?§,;:*~/\|^=[]{}()` ``.
  E-mail addresses and letters of any alphabet are accepted. `childKrateo.ssoFederation.adminGroup` takes up to 255 characters and
  `childKrateo.ssoFederation.openstackProject` up to 64, neither blank nor with control characters or line breaks. Every text value in the
  generated values is now quoted: the text changes once, its parsed content does not.
  Each customer platform's control plane restarts once with this upgrade, and its Helm releases whose values text changed are upgraded.
