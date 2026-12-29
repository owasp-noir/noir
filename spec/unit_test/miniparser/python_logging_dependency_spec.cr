require "spec"
require "../../../src/miniparsers/python_logging_dependency"

private def logging_dependency?(body : String, imports = "import logging\nlogger = logging.getLogger(__name__)")
  source = "#{imports}\ndef observe(req, session):\n" + body.lines.map { |line| "    #{line}" }.join('\n')
  index = Noir::PythonSourceIndex.parse(source)
  fn = index.functions.find!(&.name.==("observe"))
  Noir::PythonLoggingDependency.new(index, fn, "req").logging_only?(source.lines)
end

describe Noir::PythonLoggingDependency do
  it "recognizes a logger with an arbitrary name" do
    logging_dependency?(%q(out.info(req.query_params.get("trace"))), "import logging as l\nout = l.getLogger(__name__)").should be_true
  end

  it "recognizes an imported logging function" do
    logging_dependency?(%q(note(req.cookies.get("id"))), "from logging import warning as note").should be_true
  end

  it "requires evidence of persistence of the same record" do
    body = %q(entry = Event(event="read", value=req.query_params.get("trace")))
    imports = "from models import AuditLog as Event"
    logging_dependency?("#{body}\nsession.add(entry)", imports).should be_true
    logging_dependency?("#{body}\nsession.add(other)", imports).should be_false
    logging_dependency?(body, imports).should be_false
  end

  it "does not trust a logger name alone" do
    logging_dependency?(%q(logger.info(req.headers.get("x"))), "from service import logger").should be_false
  end

  it "keeps a mandatory lookup even beside a genuine log call" do
    logging_dependency?("logger.info('read')\nreq.headers['token']").should be_false
    logging_dependency?("data = {**req.query_params}\nlogger.info(data['page'])").should be_false
  end

  it "requires the logging factory to produce the receiver directly" do
    imports = "import logging\nlogger = logging.getLogger().custom()"
    logging_dependency?(%q(logger.info(req.headers.get("key"))), imports).should be_false
  end

  it "rejects a shadowed logger" do
    logging_dependency?("logger = session\nlogger.info(req.cookies.get('token'))").should be_false
  end

  it "retains dependencies that also validate, forward or expose inputs" do
    log = "key = req.headers.get('key')\nlogger.info(key)\n"
    ["return key", "raise ValueError", "assert key", "yield key", "check(key)", "req.state.key = key",
     "session['key'] = key", "session.add(key)", "if not key: raise Exception"].each do |effect|
      logging_dependency?(log + effect).should be_false
    end
  end
end
