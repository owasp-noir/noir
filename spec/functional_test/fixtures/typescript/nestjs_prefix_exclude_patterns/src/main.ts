import { RequestMethod, VersioningType } from '@nestjs/common';
import { NestFactory } from '@nestjs/core';
import { AppModule } from './app.module';
import { PUBLIC_ROUTES, SHARED_EXCLUDES } from './public-routes';

async function bootstrap() {
  const app = await NestFactory.create(AppModule);
  app.setGlobalPrefix('api', {
    exclude: [
      'auth/{*path}',
      'invites/:token',
      { path: 'hooks/{*rest}', method: RequestMethod.POST },
      'assets/*splat',
      'tenants/:id/public',
      'pages{/:slug}',
      PUBLIC_ROUTES.callbacks,
      ...SHARED_EXCLUDES,
      'legacy/(.*)',
      'old/*',
      'mid/*/end',
      'plus/+',
      'webhooks/:provider',
      ':a/vprobe',
      'v1/vlit',
      'STATUS/:x',
      'trail/:x/',
      { path: 'mirror/*rest', method: RequestMethod.GET },
      { path: 'echo', method: RequestMethod.GET },
      { path: 'relay/:x', method: RequestMethod.ALL },
      'ops/:name',
      'lists/all',
      'session/{*path}',
      'pair/{*path}',
      'quoted/:"my-id"',
      // Nothing certain is known about these: their routes keep the prefix.
      `${process.env.AREA}/{*path}`,
      { path: 'numeric/{*rest}', method: 0 },
      ':any/partial',
      'regex/:id(\\d+)',
    ],
  });
  app.enableVersioning({ type: VersioningType.URI });
  await app.listen(3000);
}
bootstrap();
