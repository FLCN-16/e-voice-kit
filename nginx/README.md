# Project domain Nginx configuration

This tree holds the Nginx configuration for `projects.thefalcon.dev`, grouped by project:

```text
nginx/
└── projects.thefalcon.dev/
    ├── nginx.conf                    # domain TLS/HTTP entry points
    └── e-voice-kit/
        └── locations.conf            # app proxy and browser example
```

The domain file includes each immediate project's `locations.conf`, so another project can be added as `projects.thefalcon.dev/<project>/locations.conf` without duplicating the TLS server block.

## E-Voice-Kit routes

- `https://projects.thefalcon.dev/e-voice-kit/` proxies to one E-Voice-Kit instance at `127.0.0.1:4000`.
- `https://projects.thefalcon.dev/e-voice-kit/rtc/v1` proxies to the app's `/rtc/v1` WebSocket endpoint. Nginx passes WebSocket upgrades and keeps long-lived connections open.
- `https://projects.thefalcon.dev/e-voice-kit/example/` serves the static browser client from `/srv/www/projects.thefalcon.dev/e-voice-kit/`.

## Install

1. Point the `projects.thefalcon.dev` DNS record at the Nginx host. Ensure the app is running on port 4000 and restrict that port to local traffic or the private application network.
2. Create `/var/www/certbot` and provision a certificate for `projects.thefalcon.dev` with an ACME webroot client using `/var/www/certbot`. The HTTP server block already serves ACME challenge files there. The TLS server block expects certificate files at `/etc/letsencrypt/live/projects.thefalcon.dev/fullchain.pem` and `privkey.pem`.
3. Install the configs and example assets:

   ```bash
   sudo mkdir -p /etc/nginx/projects.thefalcon.dev/e-voice-kit
   sudo cp nginx/projects.thefalcon.dev/nginx.conf /etc/nginx/conf.d/projects.thefalcon.dev.conf
   sudo cp nginx/projects.thefalcon.dev/e-voice-kit/locations.conf /etc/nginx/projects.thefalcon.dev/e-voice-kit/locations.conf
   sudo mkdir -p /srv/www/projects.thefalcon.dev/e-voice-kit
   sudo cp examples/webrtc-room/index.html examples/webrtc-room/app.js /srv/www/projects.thefalcon.dev/e-voice-kit/
   ```

4. Validate and reload Nginx:

   ```bash
   sudo nginx -t
   sudo systemctl reload nginx
   ```

In the WebRTC example, set the server origin to `https://projects.thefalcon.dev/e-voice-kit`. The proxy strips that prefix before forwarding to the app, preserving the app's root-level HTTP and WebSocket routes. Configure TURN servers for production networks where STUN alone cannot establish ICE connectivity.
