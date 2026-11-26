source 'https://rubygems.org'

gem 'sinatra', '~> 4.0'
gem 'sinatra-contrib', '~> 4.0'
gem 'mongoid', '~> 9.0'
gem 'puma', '~> 6.4'
gem 'rack-cors', '~> 2.0'
gem 'httparty', '~> 0.22'
gem 'rufus-scheduler', '~> 3.9'
gem 'json', '~> 2.7'

# Tracing: OTLP to otel-collector (app/telemetry.rb)
gem 'opentelemetry-sdk'
gem 'opentelemetry-exporter-otlp'
gem 'opentelemetry-instrumentation-rack'
gem 'opentelemetry-instrumentation-sinatra'
gem 'opentelemetry-instrumentation-net_http'

group :development, :test do
  gem 'rspec', '~> 3.13'
  gem 'rack-test', '~> 2.1'
  gem 'webmock', '~> 3.23'
end
