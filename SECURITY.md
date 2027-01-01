# Security policy

## Reporting a vulnerability

Please do not open a public issue. On this repository's **Security** tab, choose **Report a vulnerability**. Include the affected version, the steps to reproduce it, and the impact you expect.

## Supported versions

Only the latest release receives security fixes.

## Deployment advice

- Serve the application over HTTPS only.
- Use the read-only database login for the dashboard.
- Use a long random API key. Every developer machine holds a copy, so replace it if one is lost.
- Restrict network access to your organization. The dashboard has one shared login and does not limit sign-in attempts.
