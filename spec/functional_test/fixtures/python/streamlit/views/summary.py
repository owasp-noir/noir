from streamlit import query_params, write

write(query_params.get_all("tag"))
