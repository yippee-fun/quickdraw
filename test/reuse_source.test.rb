# frozen_string_literal: true

class ReuseSourceTest < Quickdraw::Test
	def parse(source) = Quickdraw::Reuse::Source.parse(source)

	# Whether the outline changed, and which parts did.
	def changes(before, after)
		before = parse(before)
		after = parse(after)
		[before.outline != after.outline, before.parts.zip(after.parts).each_index.reject { |index| before.parts[index] == after.parts[index] }]
	end

	SOURCE = <<~RUBY
		class Cart
			TAX = 2

			def total(items)
				items.sum { |item| item.price } + TAX
			end

			def self.empty = new([])

			scope :open do |cart|
				def helper
					1
				end

				cart.open?
			end
		end
	RUBY

	test "only a method changes when its body does" do
		assert_equal changes(SOURCE, SOURCE.sub("item.price", "item.cost")), [false, [0]]
		assert_equal changes(SOURCE, SOURCE.sub("new([])", "new([1])")), [false, [1]]
	end

	test "a method in a block, and the block, change apart" do
		assert_equal changes(SOURCE, SOURCE.sub("\t1\n", "\t2\n")), [false, [3]]
		assert_equal changes(SOURCE, SOURCE.sub("cart.open?", "cart.closed?")), [false, [2]]
	end

	test "the outline has constants, parameters, names and calls" do
		[["TAX = 2", "TAX = 3"], ["total(items)", "total(items, tax = 1)"], ["def total", "def sum"], ["scope :open", "scope :closed"], ["|cart|", "|cart, _|"]].each do |from, to|
			assert_equal changes(SOURCE, SOURCE.sub(from, to)).first, true
		end
	end

	test "comments, blank lines and where code is don't matter" do
		moved = "# A cart\n\n#{SOURCE.gsub(/^(\t+def .*)/) { "\t# A method\n\n#{$1} # Here" }}"

		assert_equal changes(SOURCE, moved), [false, []]
	end

	test "what looks like a comment or blank line in a string does" do
		source = "def a\n\t<<~TEXT\n\t\tone\n\n\t\t# two\n\tTEXT\nend\n"

		assert_equal changes(source, source.sub("# two", "# three")), [false, [0]]
		assert_equal changes(source, source.sub("one\n\n", "one\n")), [false, [0]]
		assert_equal changes("a = \"\n\n\"\n", "a = \"\n\"\n").first, true
	end

	test "magic comments matter, and so does a line that says where it is" do
		assert_equal changes("# frozen_string_literal: true\na = 1\n", "a = 1\n").first, true
		assert_equal changes("def a = 1\ndef b = __LINE__\n", "\ndef a = 1\ndef b = __LINE__\n"), [false, [1]]
	end

	test "finds the parts a call on a line runs" do
		source = parse(SOURCE)

		assert_equal source.at(4), [0]
		# A block belongs to the method it's in.
		assert_equal source.at(5), [0]
		assert_equal source.at(8), [1]
		assert_equal source.at(10), [2]
		assert_equal source.at(11), [3]
		assert_equal source.at(2), []
		assert_equal source.at(100), nil
		assert_equal parse("def a = 1; def b = 2").at(1), [0, 1]
	end

	test "a file with a syntax error is all outline" do
		assert_equal changes("def a = (", "def b = ("), [true, []]
	end
end
