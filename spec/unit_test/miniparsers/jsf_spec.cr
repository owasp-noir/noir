require "spec"
require "../../../src/miniparsers/jsf"

describe Noir::Jsf do
  it "reads legacy namespaces independent of prefixes and honors prependId" do
    source = <<-XML
      <html xmlns:x="http://java.sun.com/jsf/html" xmlns:ui="http://xmlns.jcp.org/jsf/facelets">
        <x:form prependId="false">
          <x:inputText id="q" />
          <x:inputHidden id="ignored" disabled="true" />
          <ui:remove><x:inputText id="draft" /></ui:remove>
        </x:form>
      </html>
      XML
    view = Noir::Jsf.view(source).not_nil!
    view.form_line.should eq 2
    view.fields.should eq ["q"]
    Noir::Jsf.urls("/view.xhtml", nil).should eq ["/view.xhtml"]
  end

  it "keeps only mappings for the Faces servlet" do
    source = <<-XML
      <web-app>
        <servlet><servlet-name>JSF</servlet-name><servlet-class>javax.faces.webapp.FacesServlet</servlet-class></servlet>
        <servlet-mapping><servlet-name>JSF</servlet-name><url-pattern>*.faces</url-pattern><url-pattern>/ui/*</url-pattern></servlet-mapping>
        <servlet-mapping><servlet-name>Other</servlet-name><url-pattern>/other/*</url-pattern></servlet-mapping>
      </web-app>
      XML
    patterns = Noir::Jsf.mappings(source)
    Noir::Jsf.urls("/dir/index.xhtml", patterns).should eq ["/dir/index.faces", "/ui/dir/index.xhtml"]
  end

  it "ignores non-Faces views, comments and unknown generated field names" do
    Noir::Jsf.view(%(<html><!-- xmlns:h="jakarta.faces.html" --></html>)).should be_nil
    view = Noir::Jsf.view(%(<h:form xmlns:h="jakarta.faces.html"><h:inputText id="q" /></h:form>)).not_nil!
    view.fields.should be_empty
  end

  it "keeps forms without inventing a client ID for dynamic prependId" do
    view = Noir::Jsf.view(<<-'XML').not_nil!
      <h:form xmlns:h="jakarta.faces.html" id="form" prependId="#{bean.flag}">
        <h:inputText id="name"/>
      </h:form>
      XML
    view.form_line.should_not be_nil
    view.fields.should be_empty
  end

  it "prunes hidden forms and keeps sibling form fields separate" do
    view = Noir::Jsf.view(<<-XML).not_nil!
      <h:body xmlns:h="jakarta.faces.html">
        <h:form rendered="FALSE" id="hidden"><h:inputText id="a"/></h:form>
        <h:form id="one">
          <h:inputText disabled="TRUE" id="b"/>
          <h:panelGroup><h:inputText id="c"/></h:panelGroup>
        </h:form>
        <h:inputText id="unbound"/>
        <h:form id="two"><h:inputText id="c"/></h:form>
      </h:body>
      XML
    view.form_line.should eq 3
    view.fields.should eq ["one:c", "two:c"]
  end
end
