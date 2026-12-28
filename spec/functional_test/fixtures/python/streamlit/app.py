import streamlit as st

st.write(st.query_params.get("locale"))


def reports():
    st.title("Reports")
    st.write(st.query_params["year"])


summary = st.Page("views/summary.py", url_path="summary")
home = st.Page("views/home.py", default=True)
draft = st.Page("views/draft.py")
st.navigation({"Overview": [summary, home], "Details": [st.Page(reports)]}).run()
