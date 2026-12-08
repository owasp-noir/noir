require "../../../spec_helper"
require "../../../../src/detector/detectors/specification/*"
require "../../../../src/models/code_locator"

describe "Detect Nginx config" do
  options = create_test_options
  instance = Detector::Specification::Nginx.new options

  src = <<-CONF
    server {
        listen 443 ssl;
        server_name api.example.com;
        location /v1/users { proxy_pass http://users; }
    }
    CONF

  it "detects nginx.conf with server/location blocks" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::NGINX_SPEC

    instance.detect("nginx.conf", src).should be_true
    locator.all(Noir::LocatorKeys::NGINX_SPEC).should eq ["nginx.conf"]
  end

  it "detects .conf fragments" do
    instance.detect("sites-enabled/api.conf", src).should be_true
  end

  it "detects extension-less sites-available vhosts and .j2 templates" do
    instance.detect("deploy/nginx/sites-available/myapp", src).should be_true
    instance.detect("deploy/nginx/sites-enabled/myapp", src).should be_true
    instance.detect("roles/web/templates/vhost.conf.j2", src).should be_true
    instance.detect("deploy/nginx/sites-available/README", "Enable a site with ln -s.\n").should be_false
    instance.detect("deploy/nginx/myapp", src).should be_false
  end

  it "detects nginx include fragments without server blocks" do
    instance.detect("h5bp/location/security_file_access.conf", <<-CONF).should be_true
      location ~* /\\.(?!well-known\\/) {
          deny all;
      }
      CONF
  end

  it "detects nginx templates" do
    instance.detect("nginx.tmpl", <<-CONF).should be_true
      {{ if .Enabled }}
      server {
          location /debug {
              return 200;
          }
      }
      {{ end }}
      CONF
  end

  it "rejects .conf without nginx-shape directives" do
    instance.detect("config.conf", "key = value\nfoo = bar\n").should be_false
  end

  # Its locations come from the included files, which need its host.
  it "detects a server block that only includes its locations" do
    instance.detect("nginx.conf", "server {\n    server_name a.example.com;\n    include conf.d/*.conf;\n}\n").should be_true
    instance.detect("ld.so.conf", "include /etc/ld.so.conf.d/*.conf\n").should be_false
    instance.detect("http.conf", "http {\n    include mime.types;\n}\n").should be_false
  end

  it "detects location assembled by template-action removal" do
    # `strip_template_actions` splices `loc{{ … }}ation` back together, so
    # the SHAPE_GUARD fast path must not reject template files on the raw
    # (marker-less) content.
    instance.detect("weird.tmpl", "loc{{ .X }}ation /v1 { proxy_pass http://up; }\n").should be_true
  end

  it "rejects nginx-looking words inside comments" do
    instance.detect("comment.conf", <<-CONF).should be_false
      # server {
      #   location /commented-out {
      #   }
      # }
      CONF
  end

  it "rejects INI location assignments and prose without opening brace" do
    instance.detect("settings.conf", "location = us-east-1\n").should be_false
    instance.detect("README.tmpl", "location of the backup archive\n").should be_false
  end

  it "detects location block whose opening brace is on the next line" do
    instance.detect("vhost.conf", "location /api\n{\n    proxy_pass http://app;\n}\n").should be_true
  end

  it "detects exact and regex location headers with a brace on the next line" do
    instance.detect("exact.conf", "location =/health\n{\n    proxy_pass http://app;\n}\n").should be_true
    instance.detect("regex.conf", "location ~ ^/v\\d{1,2}/items$\n{\n    proxy_pass http://app;\n}\n").should be_true
  end
end
