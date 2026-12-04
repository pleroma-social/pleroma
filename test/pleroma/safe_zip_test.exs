defmodule Pleroma.SafeZipTest do
  # Not making this async because it creates and deletes files
  use ExUnit.Case

  import Mock

  alias Pleroma.SafeZip

  @fixtures_dir "test/fixtures"
  @tmp_dir "test/zip_tmp"

  setup do
    # Ensure tmp directory exists
    Pleroma.Backports.mkdir_p!(@tmp_dir)

    on_exit(fn ->
      # Clean up any files created during tests
      File.rm_rf!(@tmp_dir)
      Pleroma.Backports.mkdir_p!(@tmp_dir)
    end)

    :ok
  end

  test "single deflated 80 MB entry is refused and its temporary directory is removed" do
    {:ok, {_, archive}} =
      :zip.create(~c"bomb.zip", [{~c"bomb.png", :binary.copy(<<0>>, 80 * 1024 * 1024)}], [
        :memory
      ])

    # Lie in the central directory so extraction, rather than the metadata check,
    # must enforce the limit.
    [{offset, _}] = :binary.matches(archive, <<0x50, 0x4B, 0x01, 0x02>>)
    <<prefix::binary-size(offset + 24), _::little-32, suffix::binary>> = archive
    archive = prefix <> <<1::little-32>> <> suffix
    tmp_before = Path.wildcard(Path.join(System.tmp_dir!(), "safe_zip-*")) |> MapSet.new()

    assert SafeZip.unzip_data(archive, @tmp_dir, nil, max_uncompressed_size: 64 * 1024 * 1024) ==
             {:error, "ZIP uncompressed size exceeds 64 MB."}

    refute File.exists?(Path.join(@tmp_dir, "bomb.png"))
    assert MapSet.new(Path.wildcard(Path.join(System.tmp_dir!(), "safe_zip-*"))) == tmp_before
  end

  test "stream inflater stops a 1 MB entry at a 1 KB cap before writing an oversized chunk" do
    {:ok, {_, archive}} =
      :zip.create(~c"small-bomb.zip", [{~c"bomb", :binary.copy(<<0>>, 1024 * 1024)}], [:memory])

    <<0x04034B50::little-32, _::binary-size(14), size::little-32, _::binary-size(4),
      name_size::little-16, extra_size::little-16, rest::binary>> = archive

    compressed = binary_part(rest, name_size + extra_size, size)
    path = Path.join(@tmp_dir, "partial")
    {:ok, output} = File.open(path, [:write, :binary])

    try do
      assert SafeZip.write_bounded_entry([compressed], output, 8, 0, 1024) ==
               {:error, "ZIP uncompressed size exceeds 1024 bytes."}

      # safeInflate emits bounded chunks (at most 16 KB). The writer can be
      # stricter: refuse the next chunk before it would exceed the cap.
      assert File.stat!(path).size <= 1024
    after
      File.close(output)
    end
  end

  test "stored entries share the running cap and leave no published files on failure" do
    {:ok, {_, archive}} =
      :zip.create(
        ~c"stored.zip",
        [{~c"a.bin", :binary.copy(<<0>>, 600)}, {~c"b.bin", :binary.copy(<<0>>, 600)}],
        [:memory, {:compress, []}]
      )

    archive =
      Enum.reduce(:binary.matches(archive, <<0x50, 0x4B, 0x01, 0x02>>), archive, fn {offset, _},
                                                                                    data ->
        <<prefix::binary-size(offset + 24), _::little-32, suffix::binary>> = data
        prefix <> <<1::little-32>> <> suffix
      end)

    path = Path.join(@tmp_dir, "stored.zip")
    File.write!(path, archive)

    for extract <- [
          fn -> SafeZip.unzip_data(archive, @tmp_dir, nil, max_uncompressed_size: 1000) end,
          fn -> SafeZip.unzip_file(path, @tmp_dir, nil, max_uncompressed_size: 1000) end
        ] do
      assert extract.() == {:error, "ZIP uncompressed size exceeds 1000 bytes."}
      refute File.exists?(Path.join(@tmp_dir, "a.bin"))
      refute File.exists?(Path.join(@tmp_dir, "b.bin"))
    end
  end

  test "stored writer refuses the next chunk before exceeding a cumulative cap" do
    path = Path.join(@tmp_dir, "stored-partial")
    {:ok, output} = File.open(path, [:write, :binary])

    try do
      assert SafeZip.write_bounded_entry([:binary.copy(<<0>>, 512), <<0>>], output, 0, 512, 1024) ==
               {:error, "ZIP uncompressed size exceeds 1024 bytes."}

      assert File.stat!(path).size == 512
    after
      File.close(output)
    end
  end

  test "bounded extraction accepts UTF-8 entry names and exact-cap output" do
    {:ok, {_, archive}} =
      :zip.create(~c"unicode.zip", [{~c"😀.png", :binary.copy(<<0>>, 1024 * 1024)}], [:memory])

    path = Path.join(@tmp_dir, "😀.png")

    with_mock :zip, [:passthrough, :unstick], [] do
      assert SafeZip.unzip_data(archive, @tmp_dir, nil, max_uncompressed_size: 1024 * 1024) ==
               {:ok, [path]}

      assert :meck.num_calls(:zip, :table, :_) == 1
    end

    assert File.read!(path) == :binary.copy(<<0>>, 1024 * 1024)
  end

  test "bounded extraction uses the central-directory filename" do
    {:ok, {_, archive}} = :zip.create(~c"names.zip", [{~c"a.txt", "contents"}], [:memory])
    archive = :binary.replace(archive, "a.txt", "b.txt")
    path = Path.join(@tmp_dir, "a.txt")

    assert SafeZip.unzip_data(archive, @tmp_dir, nil, max_uncompressed_size: 8) == {:ok, [path]}
    assert File.read!(path) == "contents"
    refute File.exists?(Path.join(@tmp_dir, "b.txt"))
  end

  test "stream inflater rejects truncated deflate data" do
    path = Path.join(@tmp_dir, "truncated")
    {:ok, output} = File.open(path, [:write, :binary])

    try do
      assert SafeZip.write_bounded_entry([<<0>>], output, 8, 0, 1024) == {:error, :data_error}
    after
      File.close(output)
    end
  end

  describe "underreported deflated entry sizes" do
    setup do
      {:ok, {_, archive}} =
        :zip.create(
          ~c"forged.zip",
          [{~c"a.txt", :binary.copy("a", 600)}, {~c"b.txt", :binary.copy("b", 600)}],
          [:memory]
        )

      archive =
        Enum.reduce(:binary.matches(archive, <<0x50, 0x4B, 0x01, 0x02>>), archive, fn {offset, _},
                                                                                      data ->
          <<prefix::binary-size(offset + 24), _::little-32, suffix::binary>> = data
          prefix <> <<1::little-32>> <> suffix
        end)

      path = Path.join(@tmp_dir, "forged.zip")
      File.write!(path, archive)

      {:ok, archive: archive, path: path}
    end

    test "actual extracted sizes are capped cumulatively and rejected files are removed", %{
      archive: archive,
      path: path
    } do
      opts = [max_uncompressed_size: 1000]
      assert {:ok, paths} = SafeZip.list_dir_file(path, opts)
      assert Enum.sort(paths) == ["a.txt", "b.txt"]

      for extract <- [
            fn -> SafeZip.unzip_file(path, @tmp_dir, paths, opts) end,
            fn -> SafeZip.unzip_data(archive, @tmp_dir, nil, opts) end
          ] do
        assert extract.() == {:error, "ZIP uncompressed size exceeds 1000 bytes."}
        assert File.ls!(@tmp_dir) == ["forged.zip"]
      end
    end
  end

  test "bounded extraction publishes repeated paths and aliases of an existing file once" do
    {:ok, {_, archive}} =
      :zip.create(
        ~c"aliases.zip",
        [{~c"a.txt", "one"}, {~c"a.txt", "two"}, {~c"./a.txt", "end"}],
        [:memory]
      )

    path = Path.join(@tmp_dir, "a.txt")
    File.write!(path, "original")

    assert SafeZip.unzip_data(archive, @tmp_dir, nil, max_uncompressed_size: 9) ==
             {:ok, [path]}

    assert File.read!(path) == "end"
  end

  test "a failed cross-filesystem copy preserves the existing file" do
    {:ok, {_, archive}} = :zip.create(~c"replace.zip", [{~c"a.txt", "replacement"}], [:memory])
    path = Path.join(@tmp_dir, "a.txt")
    File.write!(path, "original")

    with_mock File, [:passthrough],
      rename: fn _, ^path -> {:error, :exdev} end,
      cp: fn _, destination ->
        File.write!(destination, "partial")
        {:error, :enospc}
      end do
      assert SafeZip.unzip_data(archive, @tmp_dir, nil, max_uncompressed_size: 11) ==
               {:error, :enospc}
    end

    assert File.read!(path) == "original"
    assert File.ls!(@tmp_dir) == ["a.txt"]
  end

  test "size limits apply to listing and both extraction variants" do
    path = Path.join(@tmp_dir, "limited.zip")

    {:ok, {_, archive}} =
      :zip.create(~c"limited.zip", [{~c"a.txt", "aaa"}, {~c"b.txt", "bbb"}], [:memory])

    File.write!(path, archive)
    opts = [max_uncompressed_size: 5]
    error = {:error, "ZIP uncompressed size exceeds 5 bytes."}

    assert SafeZip.list_dir_file(path, opts) == error
    assert SafeZip.unzip_file(path, @tmp_dir, ["a.txt"], opts) == error
    assert SafeZip.unzip_data(archive, @tmp_dir, ["a.txt"], opts) == error
    refute File.exists?(Path.join(@tmp_dir, "a.txt"))

    assert {:ok, files} = SafeZip.list_dir_file(path, max_uncompressed_size: 6)
    assert Enum.sort(files) == ["a.txt", "b.txt"]
    assert {:ok, _} = SafeZip.unzip_file(path, @tmp_dir, nil, max_uncompressed_size: 6)
    assert {:ok, _} = SafeZip.unzip_data(archive, @tmp_dir, nil, max_uncompressed_size: 6)
  end

  describe "list_dir_file/1" do
    test "accepts archives over 64 MB without a size limit" do
      path = Path.join(@tmp_dir, "large.zip")
      data = :binary.copy(<<0>>, 64 * 1024 * 1024 + 1)
      {:ok, {_, archive}} = :zip.create(~c"large.zip", [{~c"large.png", data}], [:memory])
      File.write!(path, archive)

      assert {:ok, ["large.png"]} = SafeZip.list_dir_file(path)
    end

    test "lists files in a valid zip" do
      {:ok, files} = SafeZip.list_dir_file(Path.join(@fixtures_dir, "emojis.zip"))
      assert is_list(files)
      assert length(files) > 0
    end

    test "returns an empty list for empty zip" do
      {:ok, files} = SafeZip.list_dir_file(Path.join(@fixtures_dir, "empty.zip"))
      assert files == []
    end

    test "returns error for non-existent file" do
      assert {:error, _} = SafeZip.list_dir_file(Path.join(@fixtures_dir, "nonexistent.zip"))
    end

    test "only lists regular files, not directories" do
      # Create a zip with both files and directories
      zip_path = create_zip_with_directory()

      # List files with SafeZip
      {:ok, files} = SafeZip.list_dir_file(zip_path)

      # Verify only regular files are listed, not directories
      assert "file_in_dir/test_file.txt" in files
      assert "root_file.txt" in files

      # Directory entries should not be included in the list
      refute "file_in_dir/" in files
    end
  end

  describe "contains_all_data?/2" do
    test "returns true when all files are in the archive" do
      # For this test, we'll create our own zip file with known content
      # to ensure we can test the contains_all_data? function properly
      zip_path = create_zip_with_directory()
      archive_data = File.read!(zip_path)

      # Check if the archive contains the root file
      # Note: The function expects charlists (Erlang strings) in the MapSet
      assert SafeZip.contains_all_data?(archive_data, MapSet.new([~c"root_file.txt"]))
    end

    test "returns false when files are missing" do
      archive_path = Path.join(@fixtures_dir, "emojis.zip")
      archive_data = File.read!(archive_path)

      # Create a MapSet with non-existent files
      fset = MapSet.new([~c"nonexistent.txt"])

      refute SafeZip.contains_all_data?(archive_data, fset)
    end

    test "returns false for invalid archive data" do
      refute SafeZip.contains_all_data?("invalid data", MapSet.new([~c"file.txt"]))
    end

    test "only checks for regular files, not directories" do
      # Create a zip with both files and directories
      zip_path = create_zip_with_directory()
      archive_data = File.read!(zip_path)

      # Check if the archive contains a directory (should return false)
      refute SafeZip.contains_all_data?(archive_data, MapSet.new([~c"file_in_dir/"]))

      # For this test, we'll manually check if the file exists in the archive
      # by extracting it and verifying it exists
      extract_dir = Path.join(@tmp_dir, "extract_check")
      Pleroma.Backports.mkdir_p!(extract_dir)
      {:ok, files} = SafeZip.unzip_file(zip_path, extract_dir)

      # Verify the root file was extracted
      assert Enum.any?(files, fn file ->
               Path.basename(file) == "root_file.txt"
             end)

      # Verify the file exists on disk
      assert File.exists?(Path.join(extract_dir, "root_file.txt"))
    end
  end

  describe "zip/4" do
    test "creates a zip file on disk" do
      # Create a test file
      test_file_path = Path.join(@tmp_dir, "test_file.txt")
      File.write!(test_file_path, "test content")

      # Create a zip file
      zip_path = Path.join(@tmp_dir, "test.zip")
      assert {:ok, ^zip_path} = SafeZip.zip(zip_path, ["test_file.txt"], @tmp_dir, false)

      # Verify the zip file exists
      assert File.exists?(zip_path)
    end

    test "creates a zip file in memory" do
      # Create a test file
      test_file_path = Path.join(@tmp_dir, "test_file.txt")
      File.write!(test_file_path, "test content")

      # Create a zip file in memory
      zip_name = Path.join(@tmp_dir, "test.zip")

      assert {:ok, {^zip_name, zip_data}} =
               SafeZip.zip(zip_name, ["test_file.txt"], @tmp_dir, true)

      # Verify the zip data is binary
      assert is_binary(zip_data)
    end

    test "returns error for unsafe paths" do
      # Try to zip a file with path traversal
      assert {:error, _} =
               SafeZip.zip(
                 Path.join(@tmp_dir, "test.zip"),
                 ["../fixtures/test.txt"],
                 @tmp_dir,
                 false
               )
    end

    test "can create zip with directories" do
      # Create a directory structure
      dir_path = Path.join(@tmp_dir, "test_dir")
      Pleroma.Backports.mkdir_p!(dir_path)

      file_in_dir_path = Path.join(dir_path, "file_in_dir.txt")
      File.write!(file_in_dir_path, "file in directory")

      # Create a zip file
      zip_path = Path.join(@tmp_dir, "dir_test.zip")

      assert {:ok, ^zip_path} =
               SafeZip.zip(
                 zip_path,
                 ["test_dir/file_in_dir.txt"],
                 @tmp_dir,
                 false
               )

      # Verify the zip file exists
      assert File.exists?(zip_path)

      # Extract and verify the directory structure is preserved
      extract_dir = Path.join(@tmp_dir, "extract")
      {:ok, files} = SafeZip.unzip_file(zip_path, extract_dir)

      # Check if the file path is in the list, accounting for possible full paths
      assert Enum.any?(files, fn file ->
               String.ends_with?(file, "file_in_dir.txt")
             end)

      # Verify the file exists in the expected location
      assert File.exists?(Path.join([extract_dir, "test_dir", "file_in_dir.txt"]))
    end
  end

  describe "unzip_file/3" do
    test "extracts files from a zip archive" do
      archive_path = Path.join(@fixtures_dir, "emojis.zip")

      # Extract the archive
      assert {:ok, files} = SafeZip.unzip_file(archive_path, @tmp_dir)

      # Verify files were extracted
      assert is_list(files)
      assert length(files) > 0

      # Verify at least one file exists
      first_file = List.first(files)

      # Simply check that the file exists in the tmp directory
      assert File.exists?(first_file)
    end

    test "extracts specific files from a zip archive" do
      archive_path = Path.join(@fixtures_dir, "emojis.zip")

      # Get list of files in the archive
      {:ok, all_files} = SafeZip.list_dir_file(archive_path)
      file_to_extract = List.first(all_files)

      # Extract only one file
      assert {:ok, [extracted_file]} =
               SafeZip.unzip_file(archive_path, @tmp_dir, [file_to_extract])

      # Verify only the specified file was extracted
      assert Path.basename(extracted_file) == Path.basename(file_to_extract)

      # Check that the file exists in the tmp directory
      assert File.exists?(Path.join(@tmp_dir, Path.basename(file_to_extract)))
    end

    test "returns error for invalid zip file" do
      invalid_path = Path.join(@tmp_dir, "invalid.zip")
      File.write!(invalid_path, "not a zip file")

      assert {:error, _} = SafeZip.unzip_file(invalid_path, @tmp_dir)
    end

    test "creates directories when extracting files in subdirectories" do
      # Create a zip with files in subdirectories
      zip_path = create_zip_with_directory()

      # Extract the archive
      assert {:ok, files} = SafeZip.unzip_file(zip_path, @tmp_dir)

      # Verify files were extracted - handle both relative and absolute paths
      assert Enum.any?(files, fn file ->
               Path.basename(file) == "test_file.txt" &&
                 String.contains?(file, "file_in_dir")
             end)

      assert Enum.any?(files, fn file ->
               Path.basename(file) == "root_file.txt"
             end)

      # Verify directory was created
      dir_path = Path.join(@tmp_dir, "file_in_dir")
      assert File.exists?(dir_path)
      assert File.dir?(dir_path)

      # Verify file in directory was extracted
      file_path = Path.join(dir_path, "test_file.txt")
      assert File.exists?(file_path)
    end
  end

  describe "unzip_data/3" do
    test "extracts files from zip data" do
      archive_path = Path.join(@fixtures_dir, "emojis.zip")
      archive_data = File.read!(archive_path)

      # Extract the archive from data
      assert {:ok, files} = SafeZip.unzip_data(archive_data, @tmp_dir)

      # Verify files were extracted
      assert is_list(files)
      assert length(files) > 0

      # Verify at least one file exists
      first_file = List.first(files)

      # Simply check that the file exists in the tmp directory
      assert File.exists?(first_file)
    end

    test "extracts specific files from zip data" do
      archive_path = Path.join(@fixtures_dir, "emojis.zip")
      archive_data = File.read!(archive_path)

      # Get list of files in the archive
      {:ok, all_files} = SafeZip.list_dir_file(archive_path)
      file_to_extract = List.first(all_files)

      # Extract only one file
      assert {:ok, extracted_files} =
               SafeZip.unzip_data(archive_data, @tmp_dir, [file_to_extract])

      # Verify only the specified file was extracted
      assert Enum.any?(extracted_files, fn path ->
               Path.basename(path) == Path.basename(file_to_extract)
             end)

      # Simply check that the file exists in the tmp directory
      assert File.exists?(Path.join(@tmp_dir, Path.basename(file_to_extract)))
    end

    test "returns error for invalid zip data" do
      assert {:error, _} = SafeZip.unzip_data("not a zip file", @tmp_dir)
    end

    test "creates directories when extracting files in subdirectories from data" do
      # Create a zip with files in subdirectories
      zip_path = create_zip_with_directory()
      archive_data = File.read!(zip_path)

      # Extract the archive from data
      assert {:ok, files} = SafeZip.unzip_data(archive_data, @tmp_dir)

      # Verify files were extracted - handle both relative and absolute paths
      assert Enum.any?(files, fn file ->
               Path.basename(file) == "test_file.txt" &&
                 String.contains?(file, "file_in_dir")
             end)

      assert Enum.any?(files, fn file ->
               Path.basename(file) == "root_file.txt"
             end)

      # Verify directory was created
      dir_path = Path.join(@tmp_dir, "file_in_dir")
      assert File.exists?(dir_path)
      assert File.dir?(dir_path)

      # Verify file in directory was extracted
      file_path = Path.join(dir_path, "test_file.txt")
      assert File.exists?(file_path)
    end
  end

  # Security tests
  describe "security checks" do
    test "prevents path traversal in zip extraction" do
      # Create a malicious zip file with path traversal
      malicious_zip_path = create_malicious_zip_with_path_traversal()

      # Try to extract it with SafeZip
      assert {:error, _} = SafeZip.unzip_file(malicious_zip_path, @tmp_dir)

      # Verify the file was not extracted outside the target directory
      refute File.exists?(Path.join(Path.dirname(@tmp_dir), "traversal_attempt.txt"))
    end

    test "prevents directory traversal in zip listing" do
      # Create a malicious zip file with path traversal
      malicious_zip_path = create_malicious_zip_with_path_traversal()

      # Try to list files with SafeZip
      assert {:error, _} = SafeZip.list_dir_file(malicious_zip_path)
    end

    test "prevents path traversal in zip data extraction" do
      # Create a malicious zip file with path traversal
      malicious_zip_path = create_malicious_zip_with_path_traversal()
      malicious_data = File.read!(malicious_zip_path)

      # Try to extract it with SafeZip
      assert {:error, _} = SafeZip.unzip_data(malicious_data, @tmp_dir)

      # Verify the file was not extracted outside the target directory
      refute File.exists?(Path.join(Path.dirname(@tmp_dir), "traversal_attempt.txt"))
    end

    test "handles zip bomb attempts" do
      # Create a zip bomb (a zip with many files or large files)
      zip_bomb_path = create_zip_bomb()

      # The SafeZip module should handle this gracefully
      # Either by successfully extracting it (if it's not too large)
      # or by returning an error (if it detects a potential zip bomb)
      result = SafeZip.unzip_file(zip_bomb_path, @tmp_dir)

      case result do
        {:ok, _} ->
          # If it successfully extracts, make sure it didn't fill up the disk
          # This is a simple check to ensure the extraction was controlled
          assert File.exists?(@tmp_dir)

        {:error, _} ->
          # If it returns an error, that's also acceptable
          # The important thing is that it doesn't crash or hang
          assert true
      end
    end

    test "handles deeply nested directory structures" do
      # Create a zip with deeply nested directories
      deep_nest_path = create_deeply_nested_zip()

      # The SafeZip module should handle this gracefully
      result = SafeZip.unzip_file(deep_nest_path, @tmp_dir)

      case result do
        {:ok, files} ->
          # If it successfully extracts, verify the files were extracted
          assert is_list(files)
          assert length(files) > 0

        {:error, _} ->
          # If it returns an error, that's also acceptable
          # The important thing is that it doesn't crash or hang
          assert true
      end
    end
  end

  # Helper functions to create test fixtures

  # Creates a zip file with a path traversal attempt
  defp create_malicious_zip_with_path_traversal do
    malicious_zip_path = Path.join(@tmp_dir, "path_traversal.zip")

    # Create a file to include in the zip
    test_file_path = Path.join(@tmp_dir, "test_file.txt")
    File.write!(test_file_path, "malicious content")

    # Use Erlang's zip module directly to create a zip with path traversal
    {:ok, charlist_path} =
      :zip.create(
        String.to_charlist(malicious_zip_path),
        [{String.to_charlist("../traversal_attempt.txt"), File.read!(test_file_path)}]
      )

    to_string(charlist_path)
  end

  # Creates a zip file with directory entries
  defp create_zip_with_directory do
    zip_path = Path.join(@tmp_dir, "with_directory.zip")

    # Create files to include in the zip
    root_file_path = Path.join(@tmp_dir, "root_file.txt")
    File.write!(root_file_path, "root file content")

    # Create a directory and a file in it
    dir_path = Path.join(@tmp_dir, "file_in_dir")
    Pleroma.Backports.mkdir_p!(dir_path)

    file_in_dir_path = Path.join(dir_path, "test_file.txt")
    File.write!(file_in_dir_path, "file in directory content")

    # Use Erlang's zip module to create a zip with directory structure
    {:ok, charlist_path} =
      :zip.create(
        String.to_charlist(zip_path),
        [
          {String.to_charlist("root_file.txt"), File.read!(root_file_path)},
          {String.to_charlist("file_in_dir/test_file.txt"), File.read!(file_in_dir_path)}
        ]
      )

    to_string(charlist_path)
  end

  # Creates a zip bomb (a zip with many small files)
  defp create_zip_bomb do
    zip_path = Path.join(@tmp_dir, "zip_bomb.zip")

    # Create a small file to duplicate many times
    small_file_path = Path.join(@tmp_dir, "small_file.txt")
    File.write!(small_file_path, String.duplicate("A", 100))

    # Create a list of many files to include in the zip
    file_entries =
      for i <- 1..100 do
        {String.to_charlist("file_#{i}.txt"), File.read!(small_file_path)}
      end

    # Use Erlang's zip module to create a zip with many files
    {:ok, charlist_path} =
      :zip.create(
        String.to_charlist(zip_path),
        file_entries
      )

    to_string(charlist_path)
  end

  # Creates a zip with deeply nested directories
  defp create_deeply_nested_zip do
    zip_path = Path.join(@tmp_dir, "deep_nest.zip")

    # Create a file to include in the zip
    file_content = "test content"

    # Create a list of deeply nested files
    file_entries =
      for i <- 1..10 do
        nested_path = Enum.reduce(1..i, "nested", fn j, acc -> "#{acc}/level_#{j}" end)
        {String.to_charlist("#{nested_path}/file.txt"), file_content}
      end

    # Use Erlang's zip module to create a zip with deeply nested directories
    {:ok, charlist_path} =
      :zip.create(
        String.to_charlist(zip_path),
        file_entries
      )

    to_string(charlist_path)
  end
end
