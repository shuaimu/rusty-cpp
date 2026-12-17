enum E { B(), C }
fn main() { let x = E::B(); match x { E::B() => println!("{}", 1), E::C => {} } }
