import { Routes } from '@nestjs/core';
import { importedKids } from './kids';
import {
  BaseModule, ByNameModule, ChainedModule, DupModule, EnvModule, KidLocalModule, KidPModule, NestedModule,
  NsModule, SatModule, SpreadAModule, SpreadBModule, SpreadCModule, TwiceModule, TypedModule,
} from './modules';

const spreadA = [{ path: 'fsa', module: SpreadAModule }];
const spreadB = [{ path: 'fsb', module: SpreadBModule }];
export const spreadC = [{ path: 'fsc', module: SpreadCModule }];
export const spreadRoutes: Routes = [...spreadA, ...spreadB];

const localKids = [{ path: 'kl', module: KidLocalModule }];
export const kidRoutes: Routes = [
  { path: 'fkid', module: KidPModule, children: importedKids },
  { path: 'fkid2', children: localKids },
];


// app.module.ts has a BASE of its own, and so does a function here.
const BASE = 'fbase';
function unused() {
  const BASE = 'wronglocal';
  return BASE;
}
export const baseRoutes: Routes = [{ path: BASE, module: BaseModule }];

export const nsRoutes: Routes = [{ path: 'fns', module: NsModule }];
export const chainedRoutes: Routes = [{ path: 'fchained', module: ChainedModule }];

const byNameRoute = { path: 'fbyname', module: ByNameModule };
export const byNameRoutes: Routes = [byNameRoute];

const list = [{ path: 'fsat', module: SatModule }] satisfies Routes;
export { list as satRoutes };

// The last entry of a module wins.
export const dupRoutes: Routes = [
  { path: 'fdup1', module: DupModule },
  { path: 'fdup2', module: DupModule },
];

// The path is a runtime value.
const ENV = process.env.PREFIX;
export const envRoutes: Routes = [{ path: ENV, module: EnvModule }];

// Three levels.
export const deepRoutes: Routes = [{ path: 'l1', children: [{ path: 'l2', children: [NestedModule] }] }];

// Registered in two modules: which mount wins is up to Nest.
export const twiceFirst: Routes = [{ path: 'ftwice1', module: TwiceModule }];
export const twiceLast: Routes = [{ path: 'ftwice2', module: TwiceModule }];

// An object type within the type of the table.
export const typedRoutes: { path: string; module: any; children?: { path: string; module: any }[] }[] = [{ path: 'ftyped', module: TypedModule }];
