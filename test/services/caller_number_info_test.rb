require "test_helper"

class CallerNumberInfoTest < ActiveSupport::TestCase
  {
    "+390212345678" => [ "Fisso · Milano", "Landline · Milan" ],
    "+390123456789" => [ "Fisso", "Landline" ],
    "+393331234567" => [ "Cellulare", "Mobile" ],
    "+39800123456"  => [ "Numero verde", "Freephone" ],
    "+39899123456"  => [ "Numero a pagamento", "Premium-rate number" ],
    "+33612345678"  => [ "Estero · Francia", "Abroad · France" ],
    "+442071234567" => [ "Estero · Regno Unito", "Abroad · United Kingdom" ],
    # A satellite range: no country to name.
    "+881612345678" => [ "Estero", "Abroad" ]
  }.each do |number, (italian, english)|
    test "#{number} is described in both languages" do
      assert_equal italian, CallerNumberInfo.describe(number, locale: "it")
      assert_equal english, CallerNumberInfo.describe(number, locale: "en")
    end
  end

  test "nothing to say about a withheld, missing or invalid number" do
    [ nil, "", "anonymous", "12345", "+3950" ].each do |number|
      assert_nil CallerNumberInfo.describe(number, locale: "it"), number.inspect
    end
  end

  test "Norway has a name: its code NO must not be read as false" do
    assert_equal "Estero · Norvegia", CallerNumberInfo.describe("+4740612345", locale: "it")
  end
end
