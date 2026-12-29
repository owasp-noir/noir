require "spec"
require "../../../src/miniparsers/python_gradio"

private def gradio_paths(source : String)
  Noir::PythonGradio.new(Noir::PythonSourceIndex.parse(source)).apis.map(&.path).sort!
end

describe Noir::PythonGradio do
  it "resolves functions, decorated listeners, named and undocumented APIs" do
    gradio_paths(<<-PY).should eq ["/gradio_api/call/ask", "/gradio_api/call/find", "/gradio_api/call/hello", "/gradio_api/call/run"]
      import gradio as gr
      from helpers import hello as greet
      gr.ChatInterface(greet)
      with gr.Blocks():
          @gr.api
          def run(): pass
          gr.Textbox().submit(greet, api_name="find")
          gr.on(triggers=[], fn=greet, api_name="ask", api_visibility="undocumented")
      PY
  end

  it "associates Blocks with their own mounts" do
    gradio_paths(<<-PY).should eq ["/demo/gradio_api/call/start", "/ui/gradio_api/call/ping"]
      import gradio as gr
      with gr.Blocks() as first:
          @gr.api
          def start(): pass
      with gr.Blocks() as second:
          button = gr.Button()
          @button.click()
          def ping(): pass
      gr.mount_gradio_app(app, first, "/demo/")
      gr.mount_gradio_app(app, blocks=second, path="/ui")
      PY
  end

  it "suffixes duplicate names within a single app and honors server names" do
    gradio_paths(<<-PY).should eq ["/gradio_api/call/post", "/gradio_api/call/run", "/gradio_api/call/run_1"]
      import gradio as gr
      with gr.Blocks() as demo:
          @gr.api
          def run(): pass
          gr.Button().click(run)
      server = gr.Server()
      @server.api(name="post")
      def publish(): pass
      PY
  end

  it "ignores hidden, JS-only, dynamic and unrelated registrations" do
    gradio_paths(<<-PY).should be_empty
      import gradio as gr
      def greet(): pass
      gr.Interface(greet, api_visibility="private")
      gr.ChatInterface(greet, api_name=False)
      gr.api(greet, api_name=name())
      demo = gr.Interface(greet)
      gr.mount_gradio_app(app, demo, path=get_path())
      button = gr.Button()
      button.click(None, js="alert", api_name="client")
      button = Other()
      button.click(greet)
      gr = Other()
      gr.Interface(greet)
      PY
  end

  it "reserves explicit suffixes and separates duplicate counters by app" do
    paths = gradio_paths(<<-PY)
      import gradio as gr
      def run(): pass
      with gr.Blocks() as first:
          gr.Button().click(run)
          gr.Button().click(run, api_name="run_1")
          gr.Button().click(run)
          gr.Button().click(run)
      with gr.Blocks() as second:
          gr.Button().click(run)
      gr.mount_gradio_app(app, second, "/other")
      PY
    paths.should eq %w[/gradio_api/call/run /gradio_api/call/run_1 /gradio_api/call/run_2 /gradio_api/call/run_3 /other/gradio_api/call/run]
  end

  it "restores the enclosing block after a nested app and resolves later mounts" do
    gradio_paths(<<-PY).should eq %w[/a/gradio_api/call/run /a/gradio_api/call/run_1 /b/gradio_api/call/run /c/gradio_api/call/run]
      import gradio as gr
      def run(): pass
      with gr.Blocks() as outer:
          gr.Button().click(run)
          with gr.Blocks() as inner:
              gr.Button().click(run)
          gr.Button().click(run)
      with gr.Blocks() as sibling:
          gr.Button().click(run)
      gr.mount_gradio_app(app, sibling, path='/c')
      gr.mount_gradio_app(app, inner, path='/b')
      gr.mount_gradio_app(app, outer, path='/a')
      PY
  end
end
