import { NestFactory } from '@nestjs/core';
import { AppModule } from './app.module';

async function bootstrap() {
  const app = await NestFactory.create(AppModule);
  app.setGlobalPrefix('api', {
    exclude: ['old/*', 'mid/*/end', 'auth/{*path}', 'trail/:x/', 'legacy/(.*)', 'invites/:token', 'files/:file.json', 'docs(.*)', 'health/:x?', 'pair/:a-:b'],
  });
  await app.listen(3000);
}
bootstrap();
