### Changed
- **The tenant portal's KeycloakClient now registers the post-logout redirect.** Its attributes carry `post.logout.redirect.uris` with the portal's login page (`https://<portal host>/login`), so Keycloak sends the browser back to the portal after sign-out instead of refusing the redirect. Nothing changes for a platform without parent SSO.
