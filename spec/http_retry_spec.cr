# Http default_fetch — таймауты и транспортный ретрай. Сценарий бага
# «Connection Timeout во время сна»: системный сон/пробуждение рвёт
# TCP-соединения (reset/EOF на живом сокете) и глушит DNS на секунды.
# fetch обязан переживать это парой повторов и не зависать навсегда.
# Транспорт реальный (loopback-сокеты), сеть наружу не нужна.

require "spec"
require "socket"
require "../src/egui"

describe Egui::Http do
  it "default_fetch retries a dropped connection and lands the bytes" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    served = 0
    # Первый коннект убиваем без ответа (мёртвый после сна сокет),
    # второй обслуживаем руками — HTTP::Server не нужен.
    spawn do
      2.times do
        client = server.accept
        n = served
        served += 1
        if n.zero?
          client.close
        else
          client << "HTTP/1.1 200 OK\r\n" \
                    "Content-Length: 4\r\n" \
                    "Connection: close\r\n" \
                    "\r\n" \
                    "BODY"
          client.flush
          client.close
        end
      end
    end

    result = Egui::Http.default_fetch("http://127.0.0.1:#{port}/x", nil)

    result.success?.should be_true
    result.status.should eq(200)
    String.new(result.body).should eq("BODY")
    served.should eq(2) # первый коннект сброшен, ретрай дошёл
  ensure
    server.try &.close
  end

  it "gives up after the initial attempt plus two retries" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    dropped = 0
    spawn do
      3.times do
        client = server.accept
        dropped += 1
        client.close
      end
    end

    result = Egui::Http.default_fetch("http://127.0.0.1:#{port}/x", nil)

    result.status.should eq(0)
    result.error.should_not be_nil
    dropped.should eq(3) # попытка + 2 ретрая, дальше не долбим
  ensure
    server.try &.close
  end
end
