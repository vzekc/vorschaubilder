#!/usr/bin/ruby
#
# Fix the image attachments
#
# Copyright 2025 Klaus Kämpf <kkaempf@fabmail.org>
#
#

require 'digest'
require 'mysql2'
require 'rmagick'

def build_path(kind,id,checksum,extension,mode)
  path = "/var/www/forum/html/_data/#{mode}/"

  # original
  # /var/www/forum/html/_data/public/files/23/03/205265-23030b9ca715ecce8aeb3af3773917990e94c2401f2cb58822a94d50ee197a85.jpg
  # thumbnail
  # /var/www/forum/html/_data/public/thumbnail/xx/yy/<wcf3_file_thumbnail.thumbnailID>-<sha256sum>.webp

  case kind
  when :original
    path << "files"
  when :thumbnail
    path << "thumbnail"
  else
    STDERR.puts "#{__FUNCTION__} unknown kind #{kind.inspect}"
    STDERR.flush
  end

  first2 = checksum[0,2]
  path << "/#{first2}"
  Dir.mkdir(path,0755) unless File.directory?(path)
  second2 = checksum[2,2]
  path << "/#{second2}"
  Dir.mkdir(path,0755) unless File.directory?(path)

  path << "/#{id}-#{checksum}.#{extension}"
end

def build_public_file_path(id,checksum,extension)
  build_path(:original, id, checksum, extension, 'public')
end

def build_private_file_path(id,checksum,extension)
  build_path(:original, id, checksum, extension, 'private')
end

def build_thumbnail_path(id,checksum,extension)
  build_path(:thumbnail, id, checksum, extension, 'public')
end

password = ENV["PASSWORD"]

client = Mysql2::Client.new(host: "localhost", username: "forum", password: password, database: 'forum')

# find image attachments which aren't properly recognized

# run as www-data
#
# loop over wcf3_attachment with thumbnailID IS NULL
#
#  get filename, fileType, fileHash, isImage, fileID

total_attachments = 0
processed_attachments = 0

digest = Digest::SHA256.new

bad_attachments = client.query("SELECT attachmentID,isImage,fileID FROM wcf3_attachment WHERE isImage=1 AND thumbnailID IS NULL")

puts "Found #{bad_attachments.size} bad attachments #{bad_attachments.class}"

GC.enable

bad_attachments.each do |attachment|
  total_attachments += 1

  puts "Attachment is a #{attachment.class}"
  puts "#{attachment.inspect}"
  # only handle image attachments
  next unless attachment['isImage'] == 1

  attachmentId = attachment['attachmentID']
  puts "attachmentId #{attachmentId.inspect}"
  fileId = attachment['fileID']
  puts "fileId #{fileId.inspect}"
#
#  other wcf3_attachment with same fileID ?
  same_attachments = client.query("SELECT count(*) FROM wcf3_attachment WHERE fileID=#{fileId}")
  if same_attachments.size != 1
    STDERR.puts("Bad count(*) handling for same_attachments")
    STDERR.flush
    break
  end
  count = same_attachments.first['count(*)']
  if count.to_i > 1
    STDERR.puts("Found #{count} attachments for file #{fileId}")
    STDERR.flush
    break
  end
  puts "No duplicate attachments"
#
#  wcf3_file_thumbnail with fileID ?
  existing_thumbnails = client.query("SELECT count(*) FROM wcf3_file_thumbnail WHERE fileID=#{fileId}")
  if existing_thumbnails.size != 1
    STDERR.puts("Bad count(*) handling for existing_thumbnails")
    STDERR.flush
    break
  end
  count = existing_thumbnails.first['count(*)']
  if count.to_i > 1
    STDERR.puts("Found #{count} thumbnails for file #{fileId}")
    STDERR.flush
    break
  end
  puts "No duplicate thumbnails"

#  build file path
  fileData = client.query("SELECT filename, fileHash, fileExtension FROM wcf3_file WHERE fileID=#{fileId}")
  if fileData.size != 1
    STDERR.puts("File with ID #{fileId} (Attachment #{attachmentId} not found in wcf3_file")
    STDERR.flush
    break
  end
  checksum = fileData.first['fileHash']
  extension = fileData.first['fileExtension']
  
  puts "File #{fileId} is a #{extension} image, checksum #{checksum}"

  original_file = build_public_file_path(fileId,checksum,extension)
  unless File.readable?(original_file) 
    original_file = build_private_file_path(fileId,checksum,extension)
    unless File.readable?(original_file) 
      STDERR.puts("File not readable: #{original_file}")
      STDERR.flush
      break
    end
  end
  puts "Original file is at #{original_file}"

  magick = nil
  begin
    magick = Magick::ImageList.new(original_file)
  rescue => error
    STDOUT.flush
    STDERR.puts "Can't read #{original_file}: #{error}; skipping"
    STDERR.flush
    next
  end
  if magick.nil?
    STDOUT.flush
    STDERR.puts("Magick failed to read #{original_file}")
    STDERR.flush
    break
  end

  # mogrify to webp 320x240 + sha256sum
  thumbnail = magick.resize_to_fit(320,240)
  thumbnail.format = "WEBP"
  thumbnail_checksum = digest.update(thumbnail.to_blob).digest.unpack1('H*')
  puts "Thumbnail #{thumbnail_checksum}"

  # mogrify to webp 144x144 # sha256sum
  tiny_thumbnail = magick.resize_to_fit(144,144)
  tiny_thumbnail.format = "WEBP"
  tiny_thumbnail_checksum = digest.update(tiny_thumbnail.to_blob).digest.unpack1('H*')
  puts "Tiny thumbnail #{tiny_thumbnail_checksum}"

  response = query = "INSERT INTO wcf3_file_thumbnail SET fileID=#{fileId}, identifier='', fileHash='#{thumbnail_checksum}', fileExtension='webp', width=320, height=240, formatChecksum='014001f00000'"
  puts query
  client.query(query)
  puts "responses #{response.size} of #{response.class}: #{response.inspect}" if response
  query = "INSERT INTO wcf3_file_thumbnail SET fileID=#{fileId}, identifier='tiny', fileHash='#{tiny_thumbnail_checksum}', fileExtension='webp', width=144, height=144, formatChecksum='019000900000'"
  puts query
  response = client.query(query)
  puts "responses #{response.size} of #{response.class}: #{response.inspect}" if response

  new_thumbnail = client.query("SELECT thumbnailID FROM wcf3_file_thumbnail WHERE fileID=#{fileId} and identifier=''")
  if new_thumbnail.size != 1
    STDOUT.flush
    STDERR.puts("Found #{new_thumbnail.size} entries in wcf3_file_thumbnail for fileID #{fileId}")
    STDERR.flush
    next
  end
  thumbnailId = new_thumbnail.first['thumbnailID']
  puts "thumbnailId #{thumbnailId}"
  new_tiny_thumbnail = client.query("SELECT thumbnailID FROM wcf3_file_thumbnail WHERE fileID=#{fileId} and identifier='tiny'")
  if new_tiny_thumbnail.size != 1
    STDOUT.flush
    STDERR.puts("Found #{new_tiny_thumbnail.size} tiny entries in wcf3_file_thumbnail for fileID #{fileId}")
    STDERR.flush
    break
  end
  tinyThumbnailId = new_tiny_thumbnail.first['thumbnailID']
  puts "tinyThumbnailId #{tinyThumbnailId}"

  path = build_thumbnail_path(thumbnailId, thumbnail_checksum, 'webp')
  thumbnail.write(path)
  puts "Wrote thumbnail to #{path}"
  path = build_thumbnail_path(tinyThumbnailId, tiny_thumbnail_checksum, 'webp')
  tiny_thumbnail.write(path)
  puts "Wrote tiny thumbnail to #{path}"

  query = "UPDATE wcf3_attachment SET thumbnailID=#{thumbnailId},tinyThumbnailID=#{tinyThumbnailId} WHERE fileID=#{fileId}"
  puts query
  response = client.query(query)
  puts "responses #{response.size} of #{response.class}" if response
  processed_attachments += 1
  
  puts "#{processed_attachments} processed_attachments"
  STDOUT.flush
  GC.start
end

puts "Processed #{processed_attachments} of #{total_attachments}"
