require "spec"
require "../../../src/utils/har"

private def har_entry(status : Int32, size : String) : String
  <<-JSON
    {"startedDateTime": "2024-01-01T00:00:00.000Z", "time": 1,
      "request": {"method": "GET", "url": "https://h.example/#{status}", "httpVersion": "HTTP/1.1",
        "cookies": [], "headers": [], "queryString": [], "headersSize": -1, "bodySize": #{size}},
      "response": {"status": #{status}, "statusText": "OK", "httpVersion": "HTTP/1.1", "cookies": [], "headers": [],
        "content": {"size": #{size}, "mimeType": "application/json"}, "redirectURL": "",
        "headersSize": -1, "bodySize": #{size}},
      "cache": {}, "timings": {"send": 0, "wait": 0, "receive": 0}}
    JSON
end

private def har_log(*entries : String) : String
  %({"log": {"version": "1.2", "creator": {"name": "x", "version": "1"}, "entries": [#{entries.join(", ")}]}})
end

describe Noir::HarDocument do
  describe ".parse" do
    # The out-of-range sizes make the first parse fail, so the whole archive
    # goes through the retry; sizes that fit Int32 and nulls must survive it.
    it "keeps sizes that fit in Int32 and reads only the others as -1" do
      log = Noir::HarDocument.parse(har_log(
        har_entry(200, "2147483647"),
        har_entry(201, "2147483648"),
        har_entry(202, "-2147483649"),
        har_entry(203, "null"),
      ))

      expected = [2147483647, -1, -1, nil]
      log.entries.size.should eq(expected.size)
      log.entries.zip(expected).each do |entry, size|
        entry.request.body_size.should eq(size)
        entry.response.body_size.should eq(size)
        entry.response.content.size.should eq(size)
      end
      log.entries.map(&.response.status).should eq([200, 201, 202, 203])
    end

    it "still raises JSON::ParseException for malformed JSON" do
      expect_raises(JSON::ParseException) do
        Noir::HarDocument.parse("{")
      end
    end
  end
end
