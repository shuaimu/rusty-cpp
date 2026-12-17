struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    Two(D, i32, D),
    None,
}

fn main() {
    let a = E::Two(D { id: 1 }, 5, D { id: 2 });
    let b = E::None;
    let c = E::Two(D { id: 3 }, 6, D { id: 4 });
    println!("{}", 0);
}
