require "spec"
require "../../../src/miniparsers/jsp_source"

describe Noir::JspSource do
  it "removes server comments, preserves lines and treats markup separately from scriptlets" do
    source = <<-JSP
      <a href="https://example.org">한글</a><%-- <%= request.getParameter("ghost") %>
      --%><% String url = "https://example.org"; // disabled
      request.getParameter("active"); %>
      <!-- <%= request.getParameter("evaluated") %> -->
      JSP
    code = Noir::JspSource.for_analysis(source)
    code.lines.size.should eq source.lines.size
    code.should_not contain("ghost")
    code.should_not contain("disabled")
    code.should contain("active")
    code.should contain("evaluated")
    code.scan("https://example.org").size.should eq(2)
  end

  it "retains the JSP closing delimiter after a Java line comment" do
    Noir::JspSource.for_analysis("<% // example %>live").should end_with("%>live")
  end

  it "discards an unfinished server comment through EOF" do
    Noir::JspSource.for_analysis("live<%-- <%= ghost %>").should eq("live")
  end
end
