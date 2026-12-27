# frozen_string_literal: true

require "rails_helper"

# P7.27: the tandem-paragliding and parasailing templates. A paragliding passenger flies as the guest of a rated pilot
# (one each); parasailing flights are groups of places with a limit on their size and combined body mass.
RSpec.describe "Tandem-paragliding and parasailing templates" do
  let(:owner) { create(:user) }
  let(:safa) { CertificationBody.find_by!(slug: "safa") }

  def create_operator(industry, bodies: [])
    Setup::Operators::CreateOperator.run!(owner: owner, industry: industry, name: "Test #{industry}", time_zone: "Australia/Brisbane",
                                          certification_body_ids: bodies.map(&:id))
  end

  def member(operator, role: "customer", rated: false, mass: 75, date_of_birth: Date.new(1985, 1, 1))
    user = create(:user, date_of_birth: date_of_birth, body_mass_kg: mass)
    membership = create(:membership, operator: operator, user: user, user_role: operator.user_roles.find_by!(name: role), certification_level: nil)
    if rated
      held = UserCertification.create!(user: user, certification_body: safa)
      held.user_qualifications.create!(qualification: safa.qualifications.find_by!(slug: "tandem_pilot"), expires_at: 1.year.from_now)
    end
    membership.reload
  end

  def guest(name, mass: 70, date_of_birth: Date.new(1995, 1, 1)) = { name: name, body_mass_kg: mass, date_of_birth: date_of_birth }

  def load_on(operator, kind:, crew:, capacity: 12)
    vehicle = operator.vehicles.create!(name: "#{kind} #{operator.vehicles.count + 1}", registration: "X1", capacity: capacity, kind: kind)
    load = Load.new(operator: operator, max_slots: capacity, state: "open", is_open: true, name: "Trip")
    load.vehicle = vehicle
    load.crew_entries = crew.map do |key, membership|
      role = operator.crew_roles.find_by!(key: key)
      { crew_role: role, membership: membership, vehicle: (vehicle if role.vehicle_scope?) }
    end
    load.save!
    load
  end

  def manifest(operator, load, membership, ticket:, guests: nil, group_number: nil)
    Manifest::CreateSlot.run(
      access_context: ApplicationInteraction::AccessContext.new(operator.memberships.owner.first),
      load: load, membership: membership, ticket_type: operator.ticket_types.find_by!(name: ticket),
      body_mass_kg: membership.user.body_mass_kg, guests: guests, group_number: group_number
    )
  end

  describe "the templates" do
    it "can be chosen, on the aviation and water bases" do
      expect(Industry.fetch("tandem_paragliding")).to have_attributes(extends: "_aviation", icon: "paragliding", vehicle_kinds: ["van"],
                                                                      daily_log_template: "flight_log")
      expect(Industry.fetch("parasailing")).to have_attributes(extends: "_water", icon: "parachute", daily_log_template: "guest_list")
      expect(Industry.fetch("tandem_paragliding").booking).to eq("manifest_link" => "checkin")
      expect(Industry.fetch("parasailing").modules.keys).to include("limits", "crew", "equipment")
      expect(Industry.fetch("parasailing").modules.keys).not_to include("destinations", "certifications", "escorts")
    end

    it "seeds associations that rate tandem pilots" do
      expect(CertificationBody.for_industry("tandem_paragliding").map(&:slug)).to include("safa", "bhpa", "ushpa", "paragliding_operator")
      expect(safa.qualifications.pluck(:slug)).to eq(["tandem_pilot"])
    end
  end

  describe "a tandem-paragliding operator" do
    let(:operator) { create_operator("tandem_paragliding", bodies: [safa]) }
    let(:driver) { member(operator, role: "driver") }
    let(:pilots) { Array.new(3) { member(operator, role: "tandem_pilot", rated: true) } }
    let(:shuttle) { load_on(operator, kind: "van", crew: { "driver" => driver }) }

    it "gets the presets: roles, the driver, launch sites, the tandem ticket and inspected equipment" do
      expect(operator.user_roles.pluck(:name)).to include("customer", "tandem_pilot", "driver", "front_desk")
      expect(operator.destinations.pluck(:name)).to contain_exactly("North launch", "South launch")
      ticket = operator.ticket_types.find_by!(name: "Tandem flight")
      expect(ticket).to have_attributes(requires_escort: true, escort_capacity: 1)
      expect(ticket.escort_qualification.slug).to eq("tandem_pilot")
      expect(operator.equipment_kinds.ordered.map(&:key)).to eq(%w(wing harness))
      expect(operator.equipment_kinds.all?(&:inspection_form_template)).to be(true)
    end

    it "takes three passengers with three pilots on one shuttle" do
      pilots.each_with_index do |pilot, index|
        result = manifest(operator, shuttle, pilot, ticket: "Tandem flight", guests: [guest("Passenger #{index}")])
        expect(result).to be_valid, result.errors.full_messages.join(", ")
      end

      expect(shuttle.slots.count).to eq(6)
    end

    it "blocks a passenger whose would-be pilot has no tandem rating" do
      unrated = member(operator, role: "tandem_pilot")
      result = manifest(operator, shuttle, unrated, ticket: "Tandem flight", guests: [guest("Fourth")])

      expect(result).not_to be_valid
      expect(result.errors.full_messages.join).to include("cannot escort guests")
    end

    it "keeps a passenger outside the body-mass limit off" do
      result = manifest(operator, shuttle, pilots.first, ticket: "Tandem flight", guests: [guest("Heavy", mass: 130)])

      expect(result.errors.full_messages.join).to include("Heavy must weigh at most 110 kg")
    end

    it "keeps a child under the age limit off" do
      result = manifest(operator, shuttle, pilots.first, ticket: "Tandem flight",
                                                         guests: [guest("Young", date_of_birth: 8.years.ago.to_date)])

      expect(result.errors.full_messages.join).to include("Young must be at least 12 years old")
    end
  end

  describe "a parasailing operator" do
    let(:operator) { create_operator("parasailing") }
    let(:captain) { member(operator, role: "captain") }
    let(:winch) { member(operator, role: "winch_operator") }
    let(:trip) { load_on(operator, kind: "boat", crew: { "captain" => captain, "winch_operator" => winch }) }

    it "gets the presets: captain and winch operator, and the three flights with their limits" do
      expect(operator.crew_roles.ordered.map { |role| [role.key, role.required] }).to eq([["captain", true], ["winch_operator", true]])
      expect(operator.ticket_types.find_by!(name: "Triple flight").group_limits).to eq("max_group_size" => 3, "max_group_body_mass_kg" => 205)
      expect(operator.equipment_kinds.pluck(:key)).to eq(["harness"])
    end

    it "blocks a triple flight over the weight limit and takes the same riders as a tandem and a solo" do
      riders = [80, 75, 68].map { |mass| member(operator, mass: mass) }
      expect(manifest(operator, trip, riders[0], ticket: "Triple flight", group_number: 1)).to be_valid
      expect(manifest(operator, trip, riders[1], ticket: "Triple flight", group_number: 1)).to be_valid
      third = manifest(operator, trip, riders[2], ticket: "Triple flight", group_number: 1)
      expect(third.errors.full_messages.join).to include("A flight group can weigh at most 205 kg")

      solo = manifest(operator, trip, riders[2], ticket: "Solo flight", group_number: 2)
      expect(solo).to be_valid, solo.errors.full_messages.join(", ")
    end

    it "keeps a second rider off a solo flight" do
      first, second = Array.new(2) { member(operator, mass: 50) }
      expect(manifest(operator, trip, first, ticket: "Solo flight", group_number: 1)).to be_valid

      result = manifest(operator, trip, second, ticket: "Solo flight", group_number: 1)
      expect(result.errors.full_messages.join).to include("A flight group takes at most 1 people")
    end

    it "keeps a rider under the minimum body mass off" do
      result = manifest(operator, trip, member(operator, mass: 25), ticket: "Solo flight", group_number: 1)

      expect(result.errors.full_messages.join).to include("must weigh at least 30 kg")
    end
  end
end
