import streamlit as st

st.title("Dashboard")
st.write(st.query_params.team)
st.query_params["visited"] = "true"
