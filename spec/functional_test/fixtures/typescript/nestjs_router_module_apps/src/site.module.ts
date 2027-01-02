import { Module } from '@nestjs/common';
import { RouterModule } from '@nestjs/core';
import { GroupModule } from './group.module';
import { InlineModule, MountedModule, ShadowModule, SharedModule } from './modules';
import { routes, shadowRoutes } from './routes';

// A local of the same name as the imported array: never registered.
export function describeRoutes() {
  const shadowRoutes = [{ path: 'wrongshadow', module: ShadowModule }];
  return shadowRoutes.length;
}

@Module({
  imports: [
    GroupModule,
    SharedModule,
    InlineModule,
    MountedModule,
    ShadowModule,
    RouterModule.register(routes),
    RouterModule.register(shadowRoutes),
    RouterModule.register([{ path: 'inl', module: InlineModule }]),
  ],
})
export class SiteModule {}
