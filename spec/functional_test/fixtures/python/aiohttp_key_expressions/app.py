from aiohttp import web
routes = web.RouteTableDef()
SEP = '_'
NAME = 'page'
LAST = 'size'

@routes.get("/keys/0")
async def case_0(request):
    return request.query[SEP.join(['page', 'size'])]

@routes.get("/keys/1")
async def case_1(request):
    return request.query.get(SEP.join(['page', 'size']))

@routes.get("/keys/2")
async def case_2(request):
    key = SEP.join(['page', 'size'])
    return request.query[key]

@routes.get("/keys/3")
async def case_3(request):
    return request.query[('-' + '_').join(('page', 'size'))]

@routes.get("/keys/4")
async def case_4(request):
    return request.query.get(('-' + '_').join(('page', 'size')))

@routes.get("/keys/5")
async def case_5(request):
    key = ('-' + '_').join(('page', 'size'))
    return request.query[key]

@routes.get("/keys/6")
async def case_6(request):
    return request.query[f'{SEP}'.join(['page', 'size'])]

@routes.get("/keys/7")
async def case_7(request):
    return request.query.get(f'{SEP}'.join(['page', 'size']))

@routes.get("/keys/8")
async def case_8(request):
    key = f'{SEP}'.join(['page', 'size'])
    return request.query[key]

@routes.get("/keys/9")
async def case_9(request):
    return request.query['-'.join((['page', 'size']))]

@routes.get("/keys/10")
async def case_10(request):
    return request.query.get('-'.join((['page', 'size'])))

@routes.get("/keys/11")
async def case_11(request):
    key = '-'.join((['page', 'size']))
    return request.query[key]

@routes.get("/keys/12")
async def case_12(request):
    return request.query[SEP.join([NAME, LAST])]

@routes.get("/keys/13")
async def case_13(request):
    return request.query.get(SEP.join([NAME, LAST]))

@routes.get("/keys/14")
async def case_14(request):
    key = SEP.join([NAME, LAST])
    return request.query[key]

@routes.get("/keys/15")
async def case_15(request):
    return request.query['-'.join(['_'.join(['a', 'b']), 'end'])]

@routes.get("/keys/16")
async def case_16(request):
    return request.query.get('-'.join(['_'.join(['a', 'b']), 'end']))

@routes.get("/keys/17")
async def case_17(request):
    key = '-'.join(['_'.join(['a', 'b']), 'end'])
    return request.query[key]

@routes.get("/keys/18")
async def case_18(request):
    return request.query['page'[0]]

@routes.get("/keys/19")
async def case_19(request):
    return request.query.get('page'[0])

@routes.get("/keys/20")
async def case_20(request):
    key = 'page'[0]
    return request.query[key]

@routes.get("/keys/21")
async def case_21(request):
    return request.query['검색'[1]]

@routes.get("/keys/22")
async def case_22(request):
    return request.query.get('검색'[1])

@routes.get("/keys/23")
async def case_23(request):
    key = '검색'[1]
    return request.query[key]

@routes.get("/keys/24")
async def case_24(request):
    return request.query['page'[-1]]

@routes.get("/keys/25")
async def case_25(request):
    return request.query.get('page'[-1])

@routes.get("/keys/26")
async def case_26(request):
    key = 'page'[-1]
    return request.query[key]

@routes.get("/keys/27")
async def case_27(request):
    return request.query[('unused', 'page')[1]]

@routes.get("/keys/28")
async def case_28(request):
    return request.query.get(('unused', 'page')[1])

@routes.get("/keys/29")
async def case_29(request):
    key = ('unused', 'page')[1]
    return request.query[key]

@routes.get("/keys/30")
async def case_30(request):
    return request.query[['page', 'size'][0]]

@routes.get("/keys/31")
async def case_31(request):
    return request.query.get(['page', 'size'][0])

@routes.get("/keys/32")
async def case_32(request):
    key = ['page', 'size'][0]
    return request.query[key]

@routes.get("/keys/33")
async def case_33(request):
    return request.query[{'key': 'page'}['key']]

@routes.get("/keys/34")
async def case_34(request):
    return request.query.get({'key': 'page'}['key'])

@routes.get("/keys/35")
async def case_35(request):
    key = {'key': 'page'}['key']
    return request.query[key]

@routes.get("/keys/36")
async def case_36(request):
    return request.query[{'key': 'old', 'key': 'page'}['key']]

@routes.get("/keys/37")
async def case_37(request):
    return request.query.get({'key': 'old', 'key': 'page'}['key'])

@routes.get("/keys/38")
async def case_38(request):
    key = {'key': 'old', 'key': 'page'}['key']
    return request.query[key]

@routes.get("/keys/39")
async def case_39(request):
    return request.query['page_size'[:4]]

@routes.get("/keys/40")
async def case_40(request):
    return request.query.get('page_size'[:4])

@routes.get("/keys/41")
async def case_41(request):
    key = 'page_size'[:4]
    return request.query[key]

@routes.get("/keys/42")
async def case_42(request):
    return request.query['page_size'[-4:]]

@routes.get("/keys/43")
async def case_43(request):
    return request.query.get('page_size'[-4:])

@routes.get("/keys/44")
async def case_44(request):
    key = 'page_size'[-4:]
    return request.query[key]

@routes.get("/keys/45")
async def case_45(request):
    return request.query['검색어'[:2]]

@routes.get("/keys/46")
async def case_46(request):
    return request.query.get('검색어'[:2])

@routes.get("/keys/47")
async def case_47(request):
    key = '검색어'[:2]
    return request.query[key]

@routes.get("/keys/48")
async def case_48(request):
    return request.query[rf'\{NAME}']

@routes.get("/keys/49")
async def case_49(request):
    return request.query.get(rf'\{NAME}')

@routes.get("/keys/50")
async def case_50(request):
    key = rf'\{NAME}'
    return request.query[key]

@routes.get("/keys/51")
async def case_51(request):
    return request.query[f'line\n{NAME}']

@routes.get("/keys/52")
async def case_52(request):
    return request.query.get(f'line\n{NAME}')

@routes.get("/keys/53")
async def case_53(request):
    key = f'line\n{NAME}'
    return request.query[key]

@routes.get("/keys/54")
async def case_54(request):
    return request.query[f'{{{NAME}}}']

@routes.get("/keys/55")
async def case_55(request):
    return request.query.get(f'{{{NAME}}}')

@routes.get("/keys/56")
async def case_56(request):
    key = f'{{{NAME}}}'
    return request.query[key]

@routes.get("/keys/57")
async def case_57(request):
    return request.query[f'{NAME + "_size"}']

@routes.get("/keys/58")
async def case_58(request):
    return request.query.get(f'{NAME + "_size"}')

@routes.get("/keys/59")
async def case_59(request):
    key = f'{NAME + "_size"}'
    return request.query[key]

@routes.get("/keys/60")
async def case_60(request):
    return request.query[f'{"page"}']

@routes.get("/keys/61")
async def case_61(request):
    return request.query.get(f'{"page"}')

@routes.get("/keys/62")
async def case_62(request):
    key = f'{"page"}'
    return request.query[key]

@routes.get("/keys/63")
async def case_63(request):
    return request.query[f'{"-".join([NAME, "size"])}']

@routes.get("/keys/64")
async def case_64(request):
    return request.query.get(f'{"-".join([NAME, "size"])}')

@routes.get("/keys/65")
async def case_65(request):
    key = f'{"-".join([NAME, "size"])}'
    return request.query[key]

@routes.get("/keys/66")
async def case_66(request):
    return request.query[f'{NAME!s}']

@routes.get("/keys/67")
async def case_67(request):
    return request.query.get(f'{NAME!s}')

@routes.get("/keys/68")
async def case_68(request):
    key = f'{NAME!s}'
    return request.query[key]

@routes.get("/keys/69")
async def case_69(request):
    return request.query[f'{NAME}' f'_{LAST}']

@routes.get("/keys/70")
async def case_70(request):
    return request.query.get(f'{NAME}' f'_{LAST}')

@routes.get("/keys/71")
async def case_71(request):
    key = f'{NAME}' f'_{LAST}'
    return request.query[key]

@routes.get("/keys/72")
async def case_72(request):
    return request.query[f"quote\'{NAME}"]

@routes.get("/keys/73")
async def case_73(request):
    return request.query.get(f"quote\'{NAME}")

@routes.get("/keys/74")
async def case_74(request):
    key = f"quote\'{NAME}"
    return request.query[key]

@routes.get("/keys/75")
async def case_75(request):
    return request.query[f'''line
{NAME}''']

@routes.get("/keys/76")
async def case_76(request):
    return request.query.get(f'''line
{NAME}''')

@routes.get("/keys/77")
async def case_77(request):
    key = f'''line
{NAME}'''
    return request.query[key]

@routes.get("/keys/78")
async def case_78(request):
    return request.query[rf'''line{NAME}''']

@routes.get("/keys/79")
async def case_79(request):
    return request.query.get(rf'''line{NAME}''')

@routes.get("/keys/80")
async def case_80(request):
    key = rf'''line{NAME}'''
    return request.query[key]

@routes.get("/keys/namespace-object")
async def namespace_object(request):
    obj = type("Keys", (), {"": "wrong"})
    return request.query.get(obj + "")

app = web.Application()
app.add_routes(routes)
