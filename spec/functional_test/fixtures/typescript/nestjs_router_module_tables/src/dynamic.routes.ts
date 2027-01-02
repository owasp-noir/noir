import { Routes } from '@nestjs/core';
import { BuiltModule, MappedModule, PushedModule } from './modules';

function build(): Routes {
  return [{ path: 'fbuilt', module: BuiltModule }];
}

export const builtRoutes = build();

export const mappedRoutes: Routes = [{ path: 'm', module: MappedModule }].map((r) => ({
  ...r,
  path: `fmapped/${r.path}`,
}));

export const pushedRoutes: Routes = [];
pushedRoutes.push({ path: 'fpushed', module: PushedModule });
