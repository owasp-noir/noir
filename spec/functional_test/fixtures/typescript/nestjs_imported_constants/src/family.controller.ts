import { Controller, Get } from '@nestjs/common';
import { ALIAS_PATH as AP, METHOD_ROUTE, BASE, TYPED, ASCONST, OBJ_PATH, FN_PATH, TRIMMED } from './paths';
import DEFAULT_PATH from './paths';
import * as P from './paths';
import { ROUTES, Route } from './consts';
import { BARREL_PATH } from './barrel';
import { ALIASED } from '@shared/aliased';
import { PKG_PATH } from '@acme/consts';

const LOCAL = 'local-same';

@Controller(LOCAL)
export class LocalSameController { @Get('x') x() {} }

@Controller(AP)
export class AliasController { @Get('x') x() {} }

@Controller('fam-method')
export class MethodConstController { @Get(METHOD_ROUTE) x() {} }

@Controller(`${BASE}/inner`)
export class TemplateController { @Get('x') x() {} }

@Controller(BASE + '-cat')
export class ConcatController { @Get('x') x() {} }

@Controller([TYPED, ASCONST])
export class ArrayController { @Get('x') x() {} }

@Controller({ path: OBJ_PATH })
export class ObjectFormController { @Get('x') x() {} }

@Controller(DEFAULT_PATH)
export class DefaultImportController { @Get('x') x() {} }

@Controller(P.ALIAS_PATH + '-ns')
export class NamespaceController { @Get('x') x() {} }

@Controller(BARREL_PATH)
export class BarrelController { @Get('x') x() {} }

@Controller(ALIASED)
export class TsAliasController { @Get('x') x() {} }

@Controller(ROUTES.widgets)
export class ObjConstController { @Get('x') x() {} }

@Controller(Route.Users)
export class EnumController { @Get('x') x() {} }

// Not literals, or outside the scan: the prefix stays unresolved.
@Controller(FN_PATH)
export class FnConstController { @Get('fn-x') x() {} }

@Controller(TRIMMED)
export class TrimmedController { @Get('trim-x') x() {} }

@Controller(PKG_PATH)
export class PackageController { @Get('pkg-x') x() {} }
