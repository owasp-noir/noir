from flask import Flask, request
app = Flask(__name__)
SEP = '_'
NAME = 'page'
LAST = 'size'

@app.get("/keys/0")
def case_0():
    return request.args[SEP.join(['page', 'size'])]

@app.get("/keys/1")
def case_1():
    return request.args.get(SEP.join(['page', 'size']))

@app.get("/keys/2")
def case_2():
    key = SEP.join(['page', 'size'])
    return request.args[key]

@app.get("/keys/3")
def case_3():
    return request.args[('-' + '_').join(('page', 'size'))]

@app.get("/keys/4")
def case_4():
    return request.args.get(('-' + '_').join(('page', 'size')))

@app.get("/keys/5")
def case_5():
    key = ('-' + '_').join(('page', 'size'))
    return request.args[key]

@app.get("/keys/6")
def case_6():
    return request.args[f'{SEP}'.join(['page', 'size'])]

@app.get("/keys/7")
def case_7():
    return request.args.get(f'{SEP}'.join(['page', 'size']))

@app.get("/keys/8")
def case_8():
    key = f'{SEP}'.join(['page', 'size'])
    return request.args[key]

@app.get("/keys/9")
def case_9():
    return request.args['-'.join((['page', 'size']))]

@app.get("/keys/10")
def case_10():
    return request.args.get('-'.join((['page', 'size'])))

@app.get("/keys/11")
def case_11():
    key = '-'.join((['page', 'size']))
    return request.args[key]

@app.get("/keys/12")
def case_12():
    return request.args[SEP.join([NAME, LAST])]

@app.get("/keys/13")
def case_13():
    return request.args.get(SEP.join([NAME, LAST]))

@app.get("/keys/14")
def case_14():
    key = SEP.join([NAME, LAST])
    return request.args[key]

@app.get("/keys/15")
def case_15():
    return request.args['-'.join(['_'.join(['a', 'b']), 'end'])]

@app.get("/keys/16")
def case_16():
    return request.args.get('-'.join(['_'.join(['a', 'b']), 'end']))

@app.get("/keys/17")
def case_17():
    key = '-'.join(['_'.join(['a', 'b']), 'end'])
    return request.args[key]

@app.get("/keys/18")
def case_18():
    return request.args['page'[0]]

@app.get("/keys/19")
def case_19():
    return request.args.get('page'[0])

@app.get("/keys/20")
def case_20():
    key = 'page'[0]
    return request.args[key]

@app.get("/keys/21")
def case_21():
    return request.args['검색'[1]]

@app.get("/keys/22")
def case_22():
    return request.args.get('검색'[1])

@app.get("/keys/23")
def case_23():
    key = '검색'[1]
    return request.args[key]

@app.get("/keys/24")
def case_24():
    return request.args['page'[-1]]

@app.get("/keys/25")
def case_25():
    return request.args.get('page'[-1])

@app.get("/keys/26")
def case_26():
    key = 'page'[-1]
    return request.args[key]

@app.get("/keys/27")
def case_27():
    return request.args[('unused', 'page')[1]]

@app.get("/keys/28")
def case_28():
    return request.args.get(('unused', 'page')[1])

@app.get("/keys/29")
def case_29():
    key = ('unused', 'page')[1]
    return request.args[key]

@app.get("/keys/30")
def case_30():
    return request.args[['page', 'size'][0]]

@app.get("/keys/31")
def case_31():
    return request.args.get(['page', 'size'][0])

@app.get("/keys/32")
def case_32():
    key = ['page', 'size'][0]
    return request.args[key]

@app.get("/keys/33")
def case_33():
    return request.args[{'key': 'page'}['key']]

@app.get("/keys/34")
def case_34():
    return request.args.get({'key': 'page'}['key'])

@app.get("/keys/35")
def case_35():
    key = {'key': 'page'}['key']
    return request.args[key]

@app.get("/keys/36")
def case_36():
    return request.args[{'key': 'old', 'key': 'page'}['key']]

@app.get("/keys/37")
def case_37():
    return request.args.get({'key': 'old', 'key': 'page'}['key'])

@app.get("/keys/38")
def case_38():
    key = {'key': 'old', 'key': 'page'}['key']
    return request.args[key]

@app.get("/keys/39")
def case_39():
    return request.args['page_size'[:4]]

@app.get("/keys/40")
def case_40():
    return request.args.get('page_size'[:4])

@app.get("/keys/41")
def case_41():
    key = 'page_size'[:4]
    return request.args[key]

@app.get("/keys/42")
def case_42():
    return request.args['page_size'[-4:]]

@app.get("/keys/43")
def case_43():
    return request.args.get('page_size'[-4:])

@app.get("/keys/44")
def case_44():
    key = 'page_size'[-4:]
    return request.args[key]

@app.get("/keys/45")
def case_45():
    return request.args['검색어'[:2]]

@app.get("/keys/46")
def case_46():
    return request.args.get('검색어'[:2])

@app.get("/keys/47")
def case_47():
    key = '검색어'[:2]
    return request.args[key]

@app.get("/keys/48")
def case_48():
    return request.args[rf'\{NAME}']

@app.get("/keys/49")
def case_49():
    return request.args.get(rf'\{NAME}')

@app.get("/keys/50")
def case_50():
    key = rf'\{NAME}'
    return request.args[key]

@app.get("/keys/51")
def case_51():
    return request.args[f'line\n{NAME}']

@app.get("/keys/52")
def case_52():
    return request.args.get(f'line\n{NAME}')

@app.get("/keys/53")
def case_53():
    key = f'line\n{NAME}'
    return request.args[key]

@app.get("/keys/54")
def case_54():
    return request.args[f'{{{NAME}}}']

@app.get("/keys/55")
def case_55():
    return request.args.get(f'{{{NAME}}}')

@app.get("/keys/56")
def case_56():
    key = f'{{{NAME}}}'
    return request.args[key]

@app.get("/keys/57")
def case_57():
    return request.args[f'{NAME + "_size"}']

@app.get("/keys/58")
def case_58():
    return request.args.get(f'{NAME + "_size"}')

@app.get("/keys/59")
def case_59():
    key = f'{NAME + "_size"}'
    return request.args[key]

@app.get("/keys/60")
def case_60():
    return request.args[f'{"page"}']

@app.get("/keys/61")
def case_61():
    return request.args.get(f'{"page"}')

@app.get("/keys/62")
def case_62():
    key = f'{"page"}'
    return request.args[key]

@app.get("/keys/63")
def case_63():
    return request.args[f'{"-".join([NAME, "size"])}']

@app.get("/keys/64")
def case_64():
    return request.args.get(f'{"-".join([NAME, "size"])}')

@app.get("/keys/65")
def case_65():
    key = f'{"-".join([NAME, "size"])}'
    return request.args[key]

@app.get("/keys/66")
def case_66():
    return request.args[f'{NAME!s}']

@app.get("/keys/67")
def case_67():
    return request.args.get(f'{NAME!s}')

@app.get("/keys/68")
def case_68():
    key = f'{NAME!s}'
    return request.args[key]

@app.get("/keys/69")
def case_69():
    return request.args[f'{NAME}' f'_{LAST}']

@app.get("/keys/70")
def case_70():
    return request.args.get(f'{NAME}' f'_{LAST}')

@app.get("/keys/71")
def case_71():
    key = f'{NAME}' f'_{LAST}'
    return request.args[key]

@app.get("/keys/72")
def case_72():
    return request.args[f"quote\'{NAME}"]

@app.get("/keys/73")
def case_73():
    return request.args.get(f"quote\'{NAME}")

@app.get("/keys/74")
def case_74():
    key = f"quote\'{NAME}"
    return request.args[key]

@app.get("/keys/75")
def case_75():
    return request.args[f'''line
{NAME}''']

@app.get("/keys/76")
def case_76():
    return request.args.get(f'''line
{NAME}''')

@app.get("/keys/77")
def case_77():
    key = f'''line
{NAME}'''
    return request.args[key]

@app.get("/keys/78")
def case_78():
    return request.args[rf'''line{NAME}''']

@app.get("/keys/79")
def case_79():
    return request.args.get(rf'''line{NAME}''')

@app.get("/keys/80")
def case_80():
    key = rf'''line{NAME}'''
    return request.args[key]

@app.get("/keys/namespace-object")
def namespace_object():
    obj = type("Keys", (), {"": "wrong"})
    return request.args.get(obj + "")
