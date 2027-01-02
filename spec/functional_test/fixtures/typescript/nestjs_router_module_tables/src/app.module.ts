import { Module } from '@nestjs/common';
import { RouterModule } from '@nestjs/core';
import { FeatureModule } from './feature.module';
import { LocalModule, OrdersModule, SelfClassModule, SelfKidModule, SelfPushModule, SelfSpreadModule, SelfTypedModule, ShopModule, TurnedModule } from './modules';
import { routes } from './routes';
import { routes as aliasARoutes } from './alias_a.routes';
import { routes as aliasBRoutes } from './alias_b.routes';
import { clash, renamedRoutes, routes as chained, starRoutes } from './barrel';
import defNameRoutes from './defname.routes';
import defLitRoutes from './deflit.routes';
import * as tables from './tables';
import { baseRoutes, byNameRoutes, deepRoutes, dupRoutes, envRoutes, kidRoutes, satRoutes, spreadC, spreadRoutes, twiceFirst, typedRoutes } from './tables';
import { blankRoutes, heldRoutes, keyedRoutes, loopRoutes, openedRoutes, patchedRoutes, pathsRoutes } from './rewritten.routes';
import './setup';
import { builtRoutes, mappedRoutes, pushedRoutes } from './dynamic.routes';
import { aliasedRoutes } from '@app/aliased.routes';

// Not the prefix tables.ts uses: that file has its own BASE.
const BASE = 'wrongbase';

export const base = BASE;

// Tables of the registering file.
const selfPart = [{ path: 'fself', module: SelfSpreadModule }];
const selfKids = [{ path: 'kid', module: SelfKidModule }, SelfClassModule];
// Adding entries leaves the first one mounted.
const selfPushed = [{ path: 'fselfpush', module: SelfPushModule }];
selfPushed.push(...JSON.parse('[]'));
// An object type within the type of the table.
const selfTyped: { path: string; module: any; children?: { path: string; module: any }[] }[] = [{ path: 'fselftyped', module: SelfTypedModule }];
// Turned around: the entry written last is not the one that wins.
const turned = [{ path: 'fturned', module: TurnedModule }, { path: 'turnedfirst', module: TurnedModule }];
turned.reverse();

@Module({
  imports: [
    RouterModule.register(routes),
    RouterModule.register(aliasARoutes),
    RouterModule.register(aliasBRoutes),
    RouterModule.register(starRoutes),
    RouterModule.register(renamedRoutes),
    RouterModule.register(clash),
    RouterModule.register(defNameRoutes),
    RouterModule.register(defLitRoutes),
    RouterModule.register(spreadRoutes),
    RouterModule.register([...spreadC]),
    RouterModule.register(kidRoutes),
    RouterModule.register(baseRoutes),
    RouterModule.register(tables.nsRoutes),
    RouterModule.register(chained),
    RouterModule.register(byNameRoutes),
    RouterModule.register(satRoutes),
    RouterModule.register(dupRoutes),
    RouterModule.register(envRoutes),
    RouterModule.register(deepRoutes),
    RouterModule.register(builtRoutes),
    RouterModule.register(mappedRoutes),
    RouterModule.register(pushedRoutes),
    RouterModule.register(aliasedRoutes),
    RouterModule.register([
      { path: '/shop', module: ShopModule, children: [OrdersModule] },
    ]),
    RouterModule.register([...selfPart, { path: 'fselfkids', children: selfKids }]),
    RouterModule.register(selfPushed),
    RouterModule.register(selfTyped),
    RouterModule.register(turned),
    RouterModule.register(twiceFirst),
    FeatureModule,
    RouterModule.register(typedRoutes),
    RouterModule.register(loopRoutes),
    RouterModule.register(heldRoutes),
    RouterModule.register(pathsRoutes),
    RouterModule.register(blankRoutes),
    RouterModule.register(openedRoutes),
    RouterModule.register(keyedRoutes),
    RouterModule.register(patchedRoutes),
  ],
})
export class AppModule {}

export class LocalRoutesModule {
  static forRoot() {
    const routes = [{ path: 'flocal', module: LocalModule }];
    return { module: LocalRoutesModule, imports: [RouterModule.register(routes)] };
  }
}
