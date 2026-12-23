require "../../spec_helper"

describe "Awsm::Component::ComponentLinker" do
  describe "#define and #get" do
    it "registers and retrieves imports" do
      linker = Awsm::Component::ComponentLinker.new
      linker.define("test-func", Awsm::Component::ComponentInstance::ExportKind::Function, 42_u32)

      import = linker.get("test-func")
      import.should_not be_nil
      import.not_nil!.kind.should eq(Awsm::Component::ComponentInstance::ExportKind::Function)
      import.not_nil!.value.should eq(42_u32)
    end

    it "returns nil for missing imports" do
      linker = Awsm::Component::ComponentLinker.new
      import = linker.get("missing")
      import.should be_nil
    end

    it "can register multiple imports" do
      linker = Awsm::Component::ComponentLinker.new
      linker.define("func1", Awsm::Component::ComponentInstance::ExportKind::Function, 1_u32)
      linker.define("func2", Awsm::Component::ComponentInstance::ExportKind::Function, 2_u32)
      linker.define("value1", Awsm::Component::ComponentInstance::ExportKind::Value, 3_u32)

      linker.get("func1").not_nil!.value.should eq(1_u32)
      linker.get("func2").not_nil!.value.should eq(2_u32)
      linker.get("value1").not_nil!.value.should eq(3_u32)
    end
  end

  describe "#has?" do
    it "returns true for existing imports" do
      linker = Awsm::Component::ComponentLinker.new
      linker.define("test", Awsm::Component::ComponentInstance::ExportKind::Function, 1_u32)
      linker.has?("test").should be_true
    end

    it "returns false for missing imports" do
      linker = Awsm::Component::ComponentLinker.new
      linker.has?("missing").should be_false
    end
  end

  describe "#instantiate" do
    it "instantiates a component with no imports or exports" do
      component = Awsm::Component::ComponentAST::Component.new
      linker = Awsm::Component::ComponentLinker.new

      instance = linker.instantiate(component)
      instance.should_not be_nil
      instance.export_names.should be_empty
    end

    it "instantiates a component with exports" do
      component = Awsm::Component::ComponentAST::Component.new

      # Add a function export
      func_export = Awsm::Component::ComponentAST::ExportFunc.new(0_u32)
      export = Awsm::Component::ComponentAST::Export.new("my-func", func_export)
      component.exports << export

      linker = Awsm::Component::ComponentLinker.new
      instance = linker.instantiate(component)

      instance.export_names.should contain("my-func")
      exported = instance.get_export("my-func").not_nil!
      exported.kind.should eq(Awsm::Component::ComponentInstance::ExportKind::Function)
      exported.index.should eq(0_u32)
    end

    it "instantiates a component with multiple export types" do
      component = Awsm::Component::ComponentAST::Component.new

      # Add various exports
      component.exports << Awsm::Component::ComponentAST::Export.new(
        "func",
        Awsm::Component::ComponentAST::ExportFunc.new(1_u32)
      )
      component.exports << Awsm::Component::ComponentAST::Export.new(
        "value",
        Awsm::Component::ComponentAST::ExportValue.new(2_u32)
      )
      component.exports << Awsm::Component::ComponentAST::Export.new(
        "type",
        Awsm::Component::ComponentAST::ExportType.new(3_u32)
      )

      linker = Awsm::Component::ComponentLinker.new
      instance = linker.instantiate(component)

      instance.export_names.size.should eq(3)
      instance.get_export("func").not_nil!.kind.should eq(Awsm::Component::ComponentInstance::ExportKind::Function)
      instance.get_export("value").not_nil!.kind.should eq(Awsm::Component::ComponentInstance::ExportKind::Value)
      instance.get_export("type").not_nil!.kind.should eq(Awsm::Component::ComponentInstance::ExportKind::Type)
    end

    it "instantiates a component with imports" do
      component = Awsm::Component::ComponentAST::Component.new

      # Add a function import
      import_desc = Awsm::Component::ComponentAST::ImportFunc.new(0_u32)
      import = Awsm::Component::ComponentAST::Import.new("imported-func", import_desc)
      component.imports << import

      # Register the import in the linker
      linker = Awsm::Component::ComponentLinker.new
      linker.define("imported-func", Awsm::Component::ComponentInstance::ExportKind::Function, 42_u32)

      instance = linker.instantiate(component)
      instance.should_not be_nil
    end

    it "fails when import is not provided" do
      component = Awsm::Component::ComponentAST::Component.new

      # Add an import but don't register it
      import_desc = Awsm::Component::ComponentAST::ImportFunc.new(0_u32)
      import = Awsm::Component::ComponentAST::Import.new("missing-func", import_desc)
      component.imports << import

      linker = Awsm::Component::ComponentLinker.new

      expect_raises(Exception, /Import not found: missing-func/) do
        linker.instantiate(component)
      end
    end

    it "fails when import kind doesn't match" do
      component = Awsm::Component::ComponentAST::Component.new

      # Add a function import
      import_desc = Awsm::Component::ComponentAST::ImportFunc.new(0_u32)
      import = Awsm::Component::ComponentAST::Import.new("test", import_desc)
      component.imports << import

      # Register as wrong kind
      linker = Awsm::Component::ComponentLinker.new
      linker.define("test", Awsm::Component::ComponentInstance::ExportKind::Value, 42_u32)

      expect_raises(Exception, /Import kind mismatch/) do
        linker.instantiate(component)
      end
    end

    it "processes types" do
      component = Awsm::Component::ComponentAST::Component.new

      # Add a type (using a simple primitive wrapped in DefinedType)
      defined_type = Awsm::Component::ComponentAST::DefinedType.new(Awsm::Component::Binary::PrimitiveType::U32)
      type = Awsm::Component::ComponentAST::Type.new(defined_type)
      component.types << type

      linker = Awsm::Component::ComponentLinker.new
      instance = linker.instantiate(component)

      # Verify type was added to instance
      instance.get_type(0_u32).should eq(0_u32)
    end
  end
end
