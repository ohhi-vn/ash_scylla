defmodule AshScylla.DataLayer.KeysetTest do
  @moduledoc """
  Direct behavioral tests for `AshScylla.DataLayer.Keyset`.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer.Keyset

  @resource AshScylla.PagedResource
  @sorts [bucket: :asc, seq: :asc]

  defp cursor(values), do: values |> :erlang.term_to_binary() |> Base.encode64()

  describe "from_context/1" do
    test "extracts an after cursor" do
      context = %{data_layer: %{keyset_opts: [after: "abc"]}}

      assert Keyset.from_context(context) == %{cursor: "abc", direction: :after}
      assert Keyset.keyset_paginated?(context)
    end

    test "extracts a before cursor" do
      context = %{data_layer: %{keyset_opts: [before: "abc"]}}

      assert Keyset.from_context(context) == %{cursor: "abc", direction: :before}
    end

    test "first page of a paginated read has a nil cursor" do
      context = %{data_layer: %{keyset_opts: [limit: 5]}}

      assert Keyset.from_context(context) == %{cursor: nil, direction: :after}
      assert Keyset.keyset_paginated?(context)
    end

    test "no keyset options means not paginated" do
      assert Keyset.from_context(%{}) == nil
      refute Keyset.keyset_paginated?(%{})
    end
  end

  describe "resolve/3" do
    test "nil cursor resolves to no clause (first page)" do
      request = %{cursor: nil, direction: :after}

      assert Keyset.resolve(request, @resource, []) == {:ok, nil}
    end

    test "valid after cursor builds a partition clause" do
      request = %{cursor: cursor(["b1", 3]), direction: :after}

      assert {:ok, clause} = Keyset.resolve(request, @resource, @sorts)

      assert clause == %{
               mode: :partition,
               columns: [:bucket, :seq],
               values: ["b1", 3],
               direction: :after
             }
    end

    test "valid before cursor builds a partition clause" do
      request = %{cursor: cursor(["b1", 3]), direction: :before}

      assert {:ok, clause} = Keyset.resolve(request, @resource, @sorts)
      assert clause.values == ["b1", 3]
      assert clause.direction == :before
    end

    test "malformed cursor is rejected as an invalid keyset" do
      request = %{cursor: "!!!", direction: :after}

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(request, @resource, @sorts)
    end

    test "cursor encoding a non-list term is rejected" do
      request = %{cursor: cursor("hello"), direction: :after}

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(request, @resource, @sorts)
    end

    test "invalid direction is rejected as an invalid keyset" do
      request = %{cursor: cursor(["b1", 3]), direction: :sideways}

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(request, @resource, @sorts)
    end

    test "invalid sort direction is rejected as an invalid keyset" do
      request = %{cursor: cursor(["b1", 3]), direction: :after}
      sorts = [bucket: :sideways, seq: :asc]

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(request, @resource, sorts)
    end

    test "sort arity mismatch is rejected as an invalid keyset" do
      request = %{cursor: cursor(["b1", 3]), direction: :after}

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(request, @resource, name: :asc)
    end

    test "sort without the partition/clustering fields is rejected explicitly" do
      request = %{cursor: cursor(["x", 1]), direction: :after}
      sorts = [name: :asc, seq: :asc]

      assert {:error, %AshScylla.Error{message: message}} =
               Keyset.resolve(request, @resource, sorts)

      assert message =~ "does not include :bucket"
    end

    test "single-column primary key resource cannot be keyset paginated" do
      request = %{cursor: cursor(["b1", 3]), direction: :after}

      assert {:error, %AshScylla.Error{message: message}} =
               Keyset.resolve(request, AshScylla.TestResource, @sorts)

      assert message =~ "cannot be paginated with a keyset"
    end
  end

  describe "layout/1 and clustering_column/1" do
    test "reads the declared partition and clustering keys" do
      assert {:ok, layout} = Keyset.layout(@resource)
      assert layout == %{partition: :bucket, clustering: :seq, order: :asc}
      assert Keyset.clustering_column(@resource) == :seq
    end

    test "single-column primary key has no clustering column" do
      assert {:error, %AshScylla.Error{}} = Keyset.layout(AshScylla.TestResource)
      assert Keyset.clustering_column(AshScylla.TestResource) == nil
    end
  end

  describe "sort_pairs/2 and sort_fields/2" do
    test "falls back to the primary key when unsorted" do
      assert Keyset.sort_pairs([], @resource) == [bucket: :asc, seq: :asc]
      assert Keyset.sort_fields([], @resource) == [:bucket, :seq]
    end

    test "normalizes bare fields and tuples" do
      assert Keyset.sort_pairs([:seq, {:bucket, :desc}], @resource) ==
               [seq: :asc, bucket: :desc]
    end
  end

  describe "partition_key_restricted?/2" do
    test "equality on the partition key restricts it" do
      filters = [%{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}}]

      assert Keyset.partition_key_restricted?(@resource, filters)
    end

    test "IN on the partition key restricts it" do
      filters = [%{operator: :in, left: %{name: :bucket}, right: %{value: ["b1"]}}]

      assert Keyset.partition_key_restricted?(@resource, filters)
    end

    test "a disjunction does not restrict the partition" do
      filters = [
        %{
          op: :or,
          left: %{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}},
          right: %{operator: :eq, left: %{name: :bucket}, right: %{value: "b2"}}
        }
      ]

      refute Keyset.partition_key_restricted?(@resource, filters)
    end

    test "equality on another column does not restrict the partition" do
      filters = [%{operator: :eq, left: %{name: :seq}, right: %{value: 3}}]

      refute Keyset.partition_key_restricted?(@resource, filters)
    end

    test "an Ash.Filter is unwrapped" do
      filter = %Ash.Filter{
        expression: %{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}}
      }

      assert Keyset.partition_key_restricted?(@resource, [filter])
    end

    test "an AND boolean expression restricts when both sides do" do
      expression = %Ash.Query.BooleanExpression{
        op: :and,
        left: %{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}},
        right: %{operator: :in, left: %{name: :bucket}, right: %{value: ["b2"]}}
      }

      assert Keyset.partition_key_restricted?(@resource, [expression])
    end

    test "an OR boolean expression does not restrict the partition" do
      expression = %Ash.Query.BooleanExpression{
        op: :or,
        left: %{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}},
        right: %{operator: :eq, left: %{name: :bucket}, right: %{value: "b2"}}
      }

      refute Keyset.partition_key_restricted?(@resource, [expression])
    end

    test "a legacy op/name filter restricts the partition" do
      assert Keyset.partition_key_restricted?(@resource, [%{op: :eq, name: :bucket}])
    end

    test "a legacy AND filter restricts when both sides do" do
      filter = %{
        op: :and,
        left: %{op: :eq, name: :bucket},
        right: %{op: :in, name: :bucket}
      }

      assert Keyset.partition_key_restricted?(@resource, [filter])
    end

    test "a function filter restricts when one argument does" do
      filter = %{
        __function__?: true,
        arguments: [%{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}}]
      }

      assert Keyset.partition_key_restricted?(@resource, [filter])
    end

    test "a reference to an attribute struct uses its name" do
      filter = %{operator: :eq, left: %Ash.Query.Ref{attribute: %{name: :bucket}}}

      assert Keyset.partition_key_restricted?(@resource, [filter])
    end

    test "a reference to a bare atom attribute uses it" do
      filter = %{operator: :eq, left: %Ash.Query.Ref{attribute: :bucket}}

      assert Keyset.partition_key_restricted?(@resource, [filter])
    end

    test "an unknown left side does not restrict the partition" do
      filter = %{operator: :eq, left: %{unknown: :shape}}

      refute Keyset.partition_key_restricted?(@resource, [filter])
    end
  end

  describe "partition_key_restricted?/2 without a declared partition key" do
    test "is false" do
      refute Keyset.partition_key_restricted?(AshScylla.TestResource, [
               %{operator: :eq, left: %{name: :id}, right: %{value: "x"}}
             ])
    end
  end

  describe "from_context/1 shape handling" do
    test "a non-map context is not paginated" do
      assert Keyset.from_context(nil) == nil
    end

    test "map keyset options are accepted" do
      assert Keyset.from_context(%{data_layer: %{keyset_opts: %{before: "abc"}}}) ==
               %{cursor: "abc", direction: :before}
    end
  end

  describe "layout/1 with a partial declaration" do
    defmodule PartialLayoutResource do
      @moduledoc false
      def __ash_scylla__(:partition_key), do: [:bucket]
      def __ash_scylla__(:clustering_key), do: []
      def __ash_scylla__(_), do: nil
    end

    test "a partition key without a clustering key is an explicit error" do
      assert {:error, %AshScylla.Error{message: message}} = Keyset.layout(PartialLayoutResource)
      assert message =~ "needs exactly one partition key and exactly one clustering key"
    end
  end

  describe "cursor decoding edge cases" do
    test "a compressed term payload is rejected" do
      request = %{cursor: Base.encode64(<<131, 80, 0, 0>>), direction: :after}

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(request, @resource, @sorts)
    end

    test "an oversized payload is rejected" do
      cursor =
        [String.duplicate("a", 20_000), 1] |> :erlang.term_to_binary() |> Base.encode64()

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(%{cursor: cursor, direction: :after}, @resource, @sorts)
    end

    test "a payload that is not an Erlang term is rejected" do
      cursor = Base.encode64(<<"not a term">>)

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(%{cursor: cursor, direction: :after}, @resource, @sorts)
    end

    test "a value that cannot be cast to its field type is rejected" do
      cursor = ["b1", :not_an_integer] |> :erlang.term_to_binary() |> Base.encode64()

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               Keyset.resolve(%{cursor: cursor, direction: :after}, @resource, @sorts)
    end

    test "a nil cursor value is accepted" do
      cursor = ["b1", nil] |> :erlang.term_to_binary() |> Base.encode64()

      assert {:ok, %{values: ["b1", nil]}} =
               Keyset.resolve(%{cursor: cursor, direction: :after}, @resource, @sorts)
    end
  end

  describe "sort_pairs/2 edge cases" do
    test "map sort entries are normalized" do
      sorts = [%{field: :seq, direction: :desc}, %{field: :bucket}]

      assert Keyset.sort_pairs(sorts, @resource) == [seq: :desc, bucket: :asc]
    end

    test "non-list sorts fall back to the primary key" do
      assert Keyset.sort_pairs(nil, @resource) == [bucket: :asc, seq: :asc]
    end
  end
end
