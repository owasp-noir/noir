import { createApp } from './src/app';

async function main() {
  if (process.argv[2] === '--version') {
    console.log(require('@nestjs/core/package.json').version);
    return;
  }

  const app = await createApp();
  await app.init();
  try {
    const express = app.getHttpAdapter().getInstance();
    const rows = express._router.stack.flatMap(({ route }) =>
      route ? Object.keys(route.methods).map(method => ({
        method: method.toUpperCase(),
        path: route.path,
      })) : [],
    );
    rows.sort((a, b) => a.path.localeCompare(b.path) || a.method.localeCompare(b.method));
    console.log(JSON.stringify(rows));
  } finally {
    await app.close();
  }
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
