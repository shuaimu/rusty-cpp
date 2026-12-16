struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// A shadow in an inner block ends with the block; the outer one is visible again.
fn main() {
    let x = D { id: 1 };
    {
        let x = D { id: 2 };
        println!("{}", x.id);
    }
    println!("{}", x.id);
}
