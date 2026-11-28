module.exports = {
  apps: [
    {
      name: "aero-alm-keeper",
      script: "./node_modules/tsx/dist/cli.mjs",
      args: "src/index.ts",
      cwd: __dirname,
      autorestart: true,
      max_restarts: 50,
      restart_delay: 5000,
      env: {
        NODE_ENV: "production"
      }
    }
  ]
};
