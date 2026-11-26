# Distributed tracing: OpenTelemetry with server spans for every Sinatra route (Rack + Sinatra instrumentation)
# and client spans for outgoing Net::HTTP calls, exported over OTLP/HTTP to the OpenTelemetry Collector
# (otel-collector:4318), which forwards to Grafana Cloud Traces in production and to the local Zipkin in dev.
# W3C trace context is continued from the caller, like the other services. A failure here never stops the API.
# Instrumentation installs only for libraries already loaded at configure time, so load them first.
require 'rack'
require 'sinatra/base'
require 'net/http'
require 'opentelemetry/sdk'
require 'opentelemetry/exporter/otlp'
require 'opentelemetry/instrumentation/rack'
require 'opentelemetry/instrumentation/sinatra'
require 'opentelemetry/instrumentation/net/http'

ENV['OTEL_SERVICE_NAME'] ||= 'localization-service'
ENV['OTEL_EXPORTER_OTLP_TRACES_ENDPOINT'] ||= 'http://otel-collector:4318/v1/traces'
ENV['OTEL_TRACES_EXPORTER'] ||= 'otlp'

begin
  OpenTelemetry::SDK.configure do |c|
    c.service_name = ENV['OTEL_SERVICE_NAME']
    c.use 'OpenTelemetry::Instrumentation::Rack'
    c.use 'OpenTelemetry::Instrumentation::Sinatra'
    c.use 'OpenTelemetry::Instrumentation::Net::HTTP'
  end
  warn "tracing: OTLP to #{ENV['OTEL_EXPORTER_OTLP_TRACES_ENDPOINT']}"
rescue StandardError => e
  warn "tracing disabled: #{e.message}"
end
