#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "../process_setup"
require_relative "../../polispec"
require_relative "index"

id, path, seconds = ARGV
abort "usage: index_worker.rb FOLDER_ID FOLDER_PATH SECONDS" unless id && path && seconds

Thread.new do
  sleep 300
  exit!(1)
end

folder = Polispec::Shield::Folder.new(id, path, nil, nil, nil, [Polispec::Shield::LEAK], false, [])
Polispec::Shield::Index.new(folder).refresh(Polispec::Shield::Index.clock + seconds.to_f)
