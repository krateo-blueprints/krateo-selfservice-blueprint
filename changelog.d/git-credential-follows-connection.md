### Changed
- **The Git credential follows the customer's connection.** A customer with their own Git connection gets
  `git-provider-credentials` from that connection, and from nowhere else; when the connection is removed, both copies go with it
  at the next pass. Customers without a connection get the platform's token (`git-provider-token-store`,
  `git-provider-token-secret`) when they are named in `git-provider-token-tenants`. After a connection was removed they get it
  again only when they are also named in the new, optional platform key `git-provider-token-after-disconnect` (a list of
  `<owner>.<instance>`; absent: nobody). On a platform that offers connections and does not set the two token keys, the mapping
  into each customer platform is new and restarts its control plane once. See docs/configuration.md.
