import gradio as gr
from gradio import Interface as UI


def normalize(name):
    return name.upper()


def greet(name):
    return normalize(name)


def summarize(text):
    return text.strip()


app = UI(greet, "text", "text")
gr.mount_gradio_app(web, app, path="/ui")

with gr.Blocks() as demo:
    text = gr.Textbox()
    run = gr.Button()
    run.click(summarize, inputs=text, outputs=text, api_name="summary")
    text.submit(greet, text, text, api_visibility="private")
    text.change(greet, text, text, api_name=False)

    @gr.api(api_name="echo")
    def repeat(value: str) -> str:
        return value


gr.mount_gradio_app(web, demo, "/demo")
