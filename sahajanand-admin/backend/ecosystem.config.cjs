// PM2 config for the backend on the server (nginx proxies /api and /uploads to 127.0.0.1:5000).
// Start:   cd /var/www/Si-website/sahajanand-admin/backend && pm2 start ecosystem.config.cjs
// Persist: pm2 save && pm2 startup   (run the command `pm2 startup` prints, once)
// .cjs because package.json sets "type": "module".
module.exports = {
  apps: [
    {
      name: 'sahajanand-api',
      script: 'server.js',
      // dotenv reads .env and express serves ./uploads relative to this folder
      cwd: __dirname,
      instances: 1,
      exec_mode: 'fork',
      autorestart: true,
      max_memory_restart: '300M',
      restart_delay: 5000,
      env: {
        NODE_ENV: 'production',
      },
    },
  ],
}
