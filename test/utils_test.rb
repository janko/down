require "test_helper"

require "down/utils"

describe Down::Utils do
  describe ".public_address?" do
    it "recognizes public and non-public addresses" do
      %w[
        8.8.8.8 93.184.216.34 172.32.0.1 100.128.0.1 2606:4700:4700::1111
        2001:4860:4860::8888 2001:1::1 ::8.8.8.8 ::ffff:8.8.8.8 ::ffff:0:8.8.8.8
        64:ff9b::808:808 2002:808:808::1
      ].each do |address|
        assert Down::Utils.public_address?(address), "expected #{address} to be public"
      end

      %w[
        0.0.0.0 10.1.2.3 100.64.0.1 127.0.0.1 127.1.2.3 169.254.169.254
        172.16.0.1 172.31.255.255 192.0.0.1 192.0.2.1 192.168.1.1 198.18.0.1
        198.51.100.1 203.0.113.1 224.0.0.1 255.255.255.255
        :: ::1 ::127.0.0.1 ::ffff:127.0.0.1 ::ffff:10.0.0.1 ::ffff:0:10.0.0.1
        64:ff9b::a00:1 64:ff9b::7f00:1 64:ff9b:1::1 100::1 100:0:0:1::1 2001::1
        2001:2::1 2001:10::1 2001:20::1 2001:db8::1 2002:7f00:1::1
        2002:a00:1::1 2002:c0a8:101::1 3fff::1 5f00::1 fc00::1 fd12::1 fe80::1
        fe80::1%lo0 fec0::1 ff02::1 foo
      ].each do |address|
        refute Down::Utils.public_address?(address), "expected #{address} not to be public"
      end
    end
  end
end
