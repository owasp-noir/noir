FROM ruby:3.3.9-slim
RUN apt-get update && apt-get install -y --no-install-recommends build-essential && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY Gemfile .
RUN bundle install
COPY src ./src
COPY dump.rb .
ENTRYPOINT ["bundle", "exec", "ruby", "dump.rb"]
