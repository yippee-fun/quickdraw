# frozen_string_literal: true

require "digest"
require "prism"

# A Ruby file in parts that can change apart from each other: the body of each
# method, and of each block that isn't in a method, and what's left, which is
# the file's outline. A part leaves out the parts inside it. Comments and blank
# lines aren't in any, so changing them changes nothing.
#
# A method's name and parameters are in the outline, not its body, since they
# matter to more than what calls it: a new method can override another, and a
# call with the wrong arguments fails before it starts.
class Quickdraw::Reuse::Source
	# Comments that change what code does.
	MAGIC_COMMENT = /\A#.*(?:coding|frozen_string_literal|shareable_constant_value|warn_indent|typed)\s*[:=]/

	Part = Struct.new(:index, :from, :to, :first_line, :last_line, :parent, :parts)

	# What's kept: the outline's digest, each part's, which parts start on each
	# line, each part's lines, and how many lines the file has.
	Parsed = Struct.new(:outline, :parts, :starts, :ranges, :lines) do
		# The parts a call on `line` runs, or nil if the file has no such line.
		# Code evaluated with a file's name can be on a line that starts no part,
		# so it's from whichever part that line is in, if any.
		def at(line)
			starting = starts[line]
			return starting if starting
			return unless line.between?(1, lines)

			inside = ranges.each_index.select { |index| line.between?(*ranges[index]) }
			inside.empty? ? inside : [inside.min_by { |index| ranges[index].last - ranges[index].first }]
		end
	end

	def self.parse(content) = new(content).call

	def initialize(content)
		@content = content.b
		@parts = []
		@starts = {}
		# Byte ranges of literals that go over several lines, where blank lines and #s are text.
		@literals = []
	end

	def call
		result = Prism.parse(@content)
		lines = @content.count("\n") + 1
		# It fails to load, whichever part is wrong.
		return Parsed.new(digest(@content), [], {}, [], lines) unless result.success?

		visit(result.value, nil, false)
		@literals << [result.data_loc.start_offset, @content.bytesize] if result.data_loc
		remove_comments(result.comments)

		outline = digest(text(0, @content.bytesize, @parts.select { |part| part.parent.nil? }))
		digests = @parts.map { |part| digest(text(part.from, part.to, part.parts)) }

		Parsed.new(outline, digests, @starts, @parts.map { |part| [part.first_line, part.last_line] }, lines)
	end

	# `part` is what `node` is in, or nil in the outline.
	private def visit(node, part, in_method)
		case node
		when Prism::DefNode
			first = [node.rparen_loc, node.parameters&.location, node.name_loc].compact.map(&:end_offset).max
			inner = add(node, first, (node.end_keyword_loc&.start_offset || node.location.end_offset), part, [node.location.start_line])
			node.compact_child_nodes.each { |child| visit(child, inner, true) }
			return
		when Prism::BlockNode, Prism::LambdaNode
			lines = [node.location.start_line, node.opening_loc.start_line].uniq

			if in_method
				# It runs as part of its method, though perhaps after it returns.
				lines.each { |line| start(line, part.index) }
			else
				first = [node.opening_loc, node.parameters&.location].compact.map(&:end_offset).max
				part = add(node, first, node.closing_loc.start_offset, part, lines)
			end
		when Prism::StringNode, Prism::InterpolatedStringNode, Prism::XStringNode, Prism::InterpolatedXStringNode, Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode, Prism::SymbolNode, Prism::InterpolatedSymbolNode
			literal(node)
		end

		node.compact_child_nodes.each { |child| visit(child, part, in_method) }
	end

	private def add(node, first, last, parent, lines)
		part = Part.new(@parts.size, first, last, node.location.start_line, node.location.end_line, parent, [])
		@parts << part
		parent.parts << part if parent
		lines.each { |line| start(line, part.index) }
		part
	end

	private def start(line, index)
		(@starts[line] ||= []) << index unless @starts[line]&.include?(index)
	end

	# A heredoc's text is apart from where it's written.
	private def literal(node)
		locations = [node.location]
		locations << node.content_loc if node.respond_to?(:content_loc)
		locations << node.closing_loc if node.respond_to?(:closing_loc)
		first = locations.compact.map(&:start_offset).min
		last = locations.compact.map(&:end_offset).max
		@literals << [first, last] if @content.byteslice(first, last - first).include?("\n")
	end

	# As spaces, so offsets stay the same. What's left blank goes with the blank lines.
	private def remove_comments(comments)
		comments.each do |comment|
			first = comment.location.start_offset
			length = comment.location.end_offset - first
			next if MAGIC_COMMENT.match?(@content.byteslice(first, length))

			@content.bytesplice(first, length, @content.byteslice(first, length).gsub(/[^\n]/n, " "))
		end
	end

	# The content from `first` to `last` without `parts`, or blank lines and
	# spaces at the ends of lines, other than in literals.
	private def text(first, last, parts)
		text = +"".b
		position = first

		parts.sort_by(&:from).each do |part|
			append(text, position, part.from)
			text << "\0"
			position = part.to
		end

		append(text, position, last)
		text.sub!(/\A\n+/, "") if first == 0
		return text unless text.include?("__LINE__")

		# Moving code that says which line it's on changes it.
		"#{@content.byteslice(0, first).count("\n")}\0#{@content.byteslice(first, last - first)}"
	end

	private def append(text, first, last)
		@merged_literals ||= merge(@literals)

		@merged_literals.each do |from, to|
			next if to <= first
			break if from >= last

			append_code(text, first, from) if from > first
			start = [first, from].max
			text << @content.byteslice(start, [to, last].min - start)
			first = [to, last].min
		end

		append_code(text, first, last) if first < last
	end

	private def append_code(text, first, last)
		text << @content.byteslice(first, last - first).gsub(/[ \t\r]*\n(?:[ \t\r]*\n)*/n, "\n")
	end

	private def merge(ranges)
		ranges.sort.each_with_object([]) do |(from, to), merged|
			if merged.any? && from <= merged.last[1]
				merged.last[1] = [merged.last[1], to].max
			else
				merged << [from, to]
			end
		end
	end

	private def digest(text) = Digest::SHA256.digest(text).byteslice(0, 8)
end
