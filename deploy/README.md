# WildWebCam web

Run `npm ci && npm run dev` in Web (Node 24). The production tester endpoint accepts only the HTTPS site origin. SES in ap-northeast-2 needs SendEmail permission limited to testers@wildwebcam.seungjuh.com and the configured TESTER_INBOX. Never put secrets in Web or the image.

Install compose.yaml and release.sh under ~/wildwebcam on the host, with a mode-600 mail.env containing AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and TESTER_INBOX. Install nginx.conf after issuing a webroot certificate under /var/www/wildwebcam. Put the verified DMG in /var/www/wildwebcam/downloads before publishing a new version. Both apps inside the image must pass stapler validate and spctl assessment.

Configure WEBCAM_DEPLOY_KEY and WEBCAM_KNOWN_HOSTS in Actions. Restrict the public key to `restrict,command="/home/ubuntu/wildwebcam/release.sh"`. Pushes to main affecting Web or the workflow build an immutable-by-convention SHA tag, then deploy via Compose. Server config changes are applied separately over administrative SSH. For rollback, set TAG to an earlier SHA and run `docker compose up -d --wait` with GHCR read access. The current successful SHA is stored in current.
