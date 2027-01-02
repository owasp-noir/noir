import { Routes } from '@nestjs/core';
import { BlankModule, HeldModule, KeyedModule, LoopModule, OpenedModule, PatchedModule, PathsModule } from './modules';

// Entries rewritten after the declaration: in a loop, through a second name,
// by another file (setup.ts).
export const loopRoutes: Routes = [{ path: 'wrongloop', module: LoopModule }];
for (const route of loopRoutes) route.path = `f${route.path}`;
export const heldRoutes: Routes = [{ path: 'wrongheld', module: HeldModule }];
const held = heldRoutes;
held[0].path = 'fheld';
export const patchedRoutes: Routes = [{ path: 'wrongpatched', module: PatchedModule }];

// A computed key and a spread may replace the path before them.
const key = 'path';
export const keyedRoutes = [{ path: 'wrongkeyed', module: KeyedModule, [key]: 'fkeyed' }];
export const openedRoutes: Routes = [{ path: 'maybe', module: OpenedModule, ...JSON.parse('{}') }];

// An entry with an empty path mounts nothing.
export const blankRoutes: Routes = [{ path: 'outer', children: [{ path: '', module: BlankModule }] }];

// A path constant written after its declaration.
const Paths = { ADMIN: 'wrongadmin' };
Paths.ADMIN = 'fadmin';
export const pathsRoutes: Routes = [{ path: Paths.ADMIN, module: PathsModule }];
